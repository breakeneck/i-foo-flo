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
    init(name: String, path: String) { self.name = name; self.path = path }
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
final class AppDelegate: NSObject, NSApplicationDelegate, NSTableViewDataSource,
                          NSTableViewDelegate, NSMenuDelegate, NSSearchFieldDelegate {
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
    var lyricsText: NSTextView!
    var lyricsHeader: NSTextField!
    var lyricsScroll: NSScrollView!
    var playlistScroll: NSScrollView!
    var lyricsPane: NSStackView?
    let queue = QueueController()
    var lyricsMinWidth: NSLayoutConstraint?
    var aiInput: NSTextField!
    var aiAnswer: NSTextView!
    var aiAnswerScroll: NSScrollView!
    var aiStatus: NSTextField!
    var aiModeButtons: [NSButton] = []      // 💡 / 🌐 / 💬, index = Kind.allCases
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

    func applicationDidFinishLaunching(_ note: Notification) {
        AppDelegate.shared = self
        NSApp.setActivationPolicy(.regular)
        buildMenu()
        buildUI()
        wirePlayer()
        wireQueue()
        wireMediaKeys()

        lib.onUpdated = { [weak self] in self?.lib.hydrateStatsFromCache(); self?.applyFilter(); self?.restoreSession(); self?.startBackfill(); self?.buildTree() }
        Ssh.onStatus = { [weak self] _ in self?.updateSshStatus() }
        lib.scan()
        startBackfill()
        let lastImport = UserDefaults.standard.double(forKey: "cfg.fm_loved_imported")
        if LastFM.shared.isEnabled,
           Date().timeIntervalSince1970 - lastImport > 7 * 86400 {
            Task {
                let n = await LastFM.shared.importLoved()
                if n > 0 { UserDefaults.standard.set(Date().timeIntervalSince1970,
                                                     forKey: "cfg.fm_loved_imported") }
                self.applyFilter()
            }
        }
        Task {
            for dir in Config.shared.libraryDirs {
                if let s = parseSftp(dir) { await Ssh.probe(host: s.host) }
            }
        }

        player.volume = Config.shared.volume
        volSlider.doubleValue = Double(player.volume)
        sortKey = Config.shared.sortKey
        sortAsc = Config.shared.sortAsc
        if !Config.shared.searchText.isEmpty { search.stringValue = Config.shared.searchText }
        orderPopup.selectItem(at: Config.shared.stopAfterMode == "always" ? 2
                             : (Config.shared.shuffle ? 1 : 0))
        setLyricsVisible(Config.shared.lyricsEnabled)
        applyAIMode()
        DispatchQueue.main.async { self.restoreSplitDividers() }
        updateSshStatus()
        isReady = true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ n: Notification) {
        Config.shared.volume = player.volume
        Config.shared.searchText = search.stringValue
        Config.shared.folderFilterPath = folderFilter ?? ""
        Config.shared.treeFilterText = treeSearch.stringValue
        Config.shared.playlistScrollY = Double(playlistScroll?.contentView.bounds.origin.y ?? 0)
        // remember which row was selected (not necessarily playing)
        if let t = track(forRow: table.selectedRow) { Config.shared.selectedTrackKey = trackKey(t) }
        // remember expanded tree nodes
        var expanded: [String] = []
        func walk(_ n: FolderNode) {
            if outline.isItemExpanded(n) { expanded.append(n.path) }
            for c in n.sortedChildren { walk(c) }
        }
        for r in treeRoots { walk(r) }
        Config.shared.treeExpanded = expanded
        if lyricsSplit != nil {
            Config.shared.splitPos0 = dividerPos(lyricsSplit, 0)
            if lyricsVisible {
                Config.shared.splitPos1 = dividerPos(lyricsSplit, 1)
            }
        }
        scrobbleIfNeeded()
    }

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

    /// Divider restore is timing-sensitive: setPosition silently no-ops
    /// until the window has finished its first layout. Apply, verify, retry.
    func restoreSplitDividers(attempt: Int = 0) {
        let p0 = Config.shared.splitPos0
        let p1 = Config.shared.splitPos1
        let w = lyricsSplit.bounds.width
        // divider 1 FIRST: moving it redistributes the left panes, so
        // divider 0 must be pinned afterwards or it drifts
        if p1 > 0, lyricsVisible {
            // sanitize a collapsed/poisoned saved position: keep the pane open
            lyricsSplit.setPosition(p1 < w - 100 ? p1 : w * 0.62, ofDividerAt: 1)
        }
        if p0 > 0 { lyricsSplit.setPosition(p0, ofDividerAt: 0) }
        if lyricsVisible, w > 0, dividerPos(lyricsSplit, 1) >= w - 2, attempt < 10 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                self.restoreSplitDividers(attempt: attempt + 1)
            }
        }
    }

    var lyricsMenuItem: NSMenuItem?

    func setLyricsVisible(_ visible: Bool) {
        lyricsVisible = visible
        lyricsMinWidth?.isActive = visible   // a hidden pane must be allowed to be 0 wide
        lyricsScroll?.isHidden = !visible
        lyricsPane?.isHidden = !visible
        lyricsButton?.state = visible ? .on : .off
        lyricsMenuItem?.state = visible ? .on : .off
        Config.shared.lyricsEnabled = visible
        if let split = lyricsSplit {
            // NSSplitView must process the isHidden change BEFORE setPosition,
            // otherwise setPosition is silently ignored (pane stays collapsed)
            split.layoutSubtreeIfNeeded()
            let w = split.bounds.width
            if visible {
                // moving divider 1 redistributes the left panes — re-pin
                // divider 0 afterwards so the tree keeps its width
                let d0 = dividerPos(split, 0)
                split.setPosition(w * 0.62, ofDividerAt: 1)
                split.setPosition(d0, ofDividerAt: 0)
            } else {
                split.setPosition(w - 1, ofDividerAt: 1)
            }
            // never persist a collapsed divider while the pane is supposed
            // to be shown — that poisons the saved state and the next
            // launch restores button=ON with a 0-width pane
            let d = dividerPos(split, 1)
            if !visible || d < w - 2 { Config.shared.splitPos1 = d }
        }
        if visible, currentTrack() != nil, currentLyrics == nil {
            if let t = currentTrack() { startLyrics(for: t) }
        }
        if visible, aiMode != nil { placeAISplit() }
    }

    // MARK: SSH status

    func updateSshStatus() {
        let hosts = Set(Config.shared.libraryDirs.compactMap { parseSftp($0)?.host })
        guard !hosts.isEmpty else { sshButton.title = ""; return }
        let states = Ssh.status
        let offline = hosts.filter { states[$0] != .online }
        if offline.isEmpty {
            sshButton.title = "🟢 SSH: \(hosts.joined(separator: ","))"
        } else {
            sshButton.title = "🔴 SSH: \(offline.joined(separator: ",")) — реконект"
        }
    }

    @objc func sshReconnect() {
        sshButton.title = "🟡 SSH: під'єднання…"
        Task {
            for dir in Config.shared.libraryDirs {
                if let s = parseSftp(dir) { await Ssh.probe(host: s.host) }
            }
            self.updateSshStatus()
            self.lib.scan()
        }
    }

    // MARK: UI

    func buildUI() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 640),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "FooBar Swift"
        window.setFrameAutosaveName("MainWindow")
        window.isRestorable = false
        window.center()

        let content = NSView(frame: window.contentView!.bounds)
        content.autoresizingMask = [.width, .height]
        window.contentView = content

        search = NSSearchField(frame: .zero)
        search.translatesAutoresizingMaskIntoConstraints = false
        search.placeholderString = "Пошук…"
        search.delegate = self
        search.target = self
        search.action = #selector(filterChanged)

        table = NSTableView()
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.doubleAction = #selector(rowDoubleClicked)
        let cols: [(String, String, CGFloat)] = [
            ("love", "♥", 30), ("title", "Назва", 280), ("artist", "Артист", 150),
            ("album", "Альбом", 150), ("dur", "Час", 55), ("plays", "▶", 40),
            ("path", "Full Path", 420),
        ]
        for (id, name, w) in cols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = name; c.width = w
            table.addTableColumn(c)
        }
        // persist user-dragged column order + widths (must be set after
        // columns exist with identifiers; restores on next launch)
        table.autosaveName = "PlaylistColumns"
        table.autosaveTableColumns = true
        let menu = NSMenu()
        menu.addItem(withTitle: "Рескан бібліотеки", action: #selector(rescan), keyEquivalent: "")
        menu.addItem(withTitle: "Перепід'єднати SSH", action: #selector(sshReconnect), keyEquivalent: "")
        menu.addItem(withTitle: "Налаштування…", action: #selector(openSettings), keyEquivalent: "")
        menu.addItem(.separator())
        ctxEditItem = menu.addItem(withTitle: "Редагувати теги… (⌘E)",
                                   action: #selector(editTagsFromMenu), keyEquivalent: "e")
        ctxQueueItem = menu.addItem(withTitle: "Додати в чергу (⌃Q)",
                                    action: #selector(addToQueue), keyEquivalent: "")
        ctxPropsItem = menu.addItem(withTitle: "Властивості файлу",
                                    action: #selector(showProperties), keyEquivalent: "")
        ctxLoveItem = menu.addItem(withTitle: "Лайкнути / зняти лайк",
                                   action: #selector(loveFromMenu), keyEquivalent: "")
        menu.addItem(.separator())
        ctxDeleteItem = menu.addItem(withTitle: "Видалити файл…",
                                     action: #selector(deleteFileFromMenu), keyEquivalent: "")
        for it in menu.items { it.target = self }
        menu.delegate = self
        table.menu = menu

        // context menu on the column headers: grouping toggle
        if table.headerView == nil { table.headerView = NSTableHeaderView() }
        let hdrMenu = NSMenu()
        groupsHdrItem = hdrMenu.addItem(withTitle: "Групувати за папками",
                                        action: #selector(toggleGroups), keyEquivalent: "")
        groupsHdrItem?.target = self
        hdrMenu.delegate = self
        headerMenu = hdrMenu
        table.headerView?.menu = hdrMenu

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        playlistScroll = scroll
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnResizing = true

        lyricsText = NSTextView()
        lyricsText.isEditable = false
        lyricsText.font = .systemFont(ofSize: 14)
        lyricsText.textContainerInset = NSSize(width: 12, height: 12)
        let lscroll = NSScrollView()
        lscroll.documentView = lyricsText
        lscroll.hasVerticalScroller = true

        lyricsScroll = lscroll

        // editable search-target header: "Artist — Title", Enter = re-query
        lyricsHeader = NSTextField(string: "")
        lyricsHeader.font = .systemFont(ofSize: 12, weight: .semibold)
        lyricsHeader.placeholderString = "Артист — Трек (Enter = шукати)"
        lyricsHeader.target = self
        lyricsHeader.action = #selector(lyricsQueryEdited)

        // folder tree (left pane), like the Qt treeView
        outline = NSOutlineView()
        let tcol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        tcol.title = "Бібліотека"
        tcol.width = 220
        outline.addTableColumn(tcol)
        outline.outlineTableColumn = tcol
        outline.dataSource = self
        outline.delegate = self
        outline.headerView = nil
        outline.rowSizeStyle = .small
        let treeMenu = NSMenu()
        treeMenu.addItem(withTitle: "Показати всі треки", action: #selector(clearFolderFilter), keyEquivalent: "")
        treeRescanItem = treeMenu.addItem(withTitle: "Рескан бібліотеки",
                                          action: #selector(rescanTreeFolder), keyEquivalent: "")
        treeDeleteItem = treeMenu.addItem(withTitle: "Видалити папку…",
                                          action: #selector(deleteFolderFromTree), keyEquivalent: "")
        for it in treeMenu.items { it.target = self }
        treeMenu.delegate = self
        self.treeMenu = treeMenu
        outline.menu = treeMenu
        let treeScroll = NSScrollView()
        treeScroll.documentView = outline
        treeScroll.hasVerticalScroller = true

        // folder filter input: typing narrows the tree to matching dirs
        treeSearch = NSSearchField(frame: .zero)
        treeSearch.placeholderString = "Фільтр папок…"
        treeSearch.toolTip = "Показати лише директорії, що співпадають з введенням"
        treeSearch.target = self
        treeSearch.action = #selector(treeFilterChanged)
        let treePane = NSStackView(views: [treeSearch, treeScroll])
        treePane.orientation = .vertical
        treePane.alignment = .leading
        treePane.spacing = 6
        treeSearch.widthAnchor.constraint(equalTo: treePane.widthAnchor).isActive = true
        treeScroll.widthAnchor.constraint(equalTo: treePane.widthAnchor).isActive = true
        treeScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        treeScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        treeScroll.setContentCompressionResistancePriority(.required, for: .vertical)
        treeSearch.setContentHuggingPriority(.required, for: .vertical)

        lyricsSplit = NSSplitView()
        lyricsSplit.isVertical = true
        lyricsSplit.dividerStyle = .thin
        lyricsSplit.translatesAutoresizingMaskIntoConstraints = false
        lyricsSplit.addArrangedSubview(treePane)
        // playlist pane: search on top, table below — lives inside the middle column
        let playlistPane = NSStackView(views: [search, scroll, queue.view])
        playlistPane.orientation = .vertical
        playlistPane.alignment = .leading
        playlistPane.spacing = 6
        search.widthAnchor.constraint(equalTo: playlistPane.widthAnchor).isActive = true
        scroll.widthAnchor.constraint(equalTo: playlistPane.widthAnchor).isActive = true
        queue.view.widthAnchor.constraint(equalTo: playlistPane.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        scroll.setContentCompressionResistancePriority(.required, for: .vertical)
        search.setContentHuggingPriority(.required, for: .vertical)
        lyricsSplit.addArrangedSubview(playlistPane)
        // lyrics pane: editable target header on top, text below
        // AI panel under the lyrics (own splitter): 💡 interpretation / 🌐 translation /
        // 💬 questions. Mode buttons sit at the bottom and toggle the panel.
        aiAnswer = NSTextView()
        aiAnswer.isEditable = false
        aiAnswer.isSelectable = true
        aiAnswer.font = .systemFont(ofSize: 12)
        aiAnswer.textContainerInset = NSSize(width: 8, height: 8)
        aiAnswer.autoresizingMask = [.width]
        let aiScroll = NSScrollView()
        aiScroll.documentView = aiAnswer
        aiScroll.hasVerticalScroller = true
        aiScroll.borderType = .lineBorder
        aiAnswerScroll = aiScroll
        aiInput = NSTextField(string: "")
        aiInput.placeholderString = "Питання про пісню… (⏎)"
        aiInput.font = .systemFont(ofSize: 12)
        aiInput.target = self
        aiInput.action = #selector(aiAsk)
        aiInput.setContentHuggingPriority(.defaultLow, for: .horizontal)
        aiGenButton = NSButton(title: "✨ Згенерувати", target: self, action: #selector(aiGenClicked))
        aiGenButton.bezelStyle = .rounded
        aiGenButton.controlSize = .small
        aiGenButton.toolTip = "Запустити Claude для цієї пісні (результат збережеться в тег)"
        aiClearButton = NSButton(title: "✕", target: self, action: #selector(aiClearChat))
        aiClearButton.bezelStyle = .rounded
        aiClearButton.controlSize = .small
        aiClearButton.toolTip = "Стерти історію питань до цієї пісні (і з тегу)"
        aiLayoutButton = NSButton(title: "⇆", target: self, action: #selector(aiLayoutClicked))
        aiLayoutButton.bezelStyle = .rounded
        aiLayoutButton.controlSize = .small
        let aiActionRow = NSStackView(views: [aiInput, aiGenButton, aiClearButton, NSView(), aiLayoutButton])
        aiActionRow.spacing = 4
        aiActionRow.setClippingResistancePriority(.defaultLow, for: .horizontal)
        for v in [aiInput, aiGenButton, aiClearButton] as [NSView] {
            v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let aiBox = NSStackView(views: [aiScroll, aiActionRow])
        aiBox.orientation = .vertical
        aiBox.alignment = .leading
        aiBox.spacing = 4
        aiScroll.widthAnchor.constraint(equalTo: aiBox.widthAnchor).isActive = true
        aiActionRow.widthAnchor.constraint(equalTo: aiBox.widthAnchor).isActive = true
        aiActionRow.setClippingResistancePriority(.defaultLow, for: .horizontal)
        aiActionRow.setHuggingPriority(.required, for: .vertical)
        aiBox.isHidden = true
        self.aiBox = aiBox
        let minBox = aiBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 80)
        minBox.priority = NSLayoutConstraint.Priority(999)
        aiBoxMinHeight = minBox
        // side-by-side layout: neither half may be squeezed shut
        let minBoxW = aiBox.widthAnchor.constraint(greaterThanOrEqualToConstant: 140)
        minBoxW.priority = NSLayoutConstraint.Priority(999)
        aiBoxMinWidth = minBoxW
        let minLyrW = lscroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 140)
        minLyrW.priority = NSLayoutConstraint.Priority(999)
        aiLyricsMinWidth = minLyrW
        for v in [lscroll, aiBox, aiScroll] as [NSView] {
            v.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        }
        // click a line in the lyrics ↔ the same line lights up in the translation
        lyricsText.delegate = self
        aiAnswer.delegate = self

        aiSplit = NSSplitView()
        aiSplit.isVertical = false
        aiSplit.dividerStyle = .thin
        aiSplit.addArrangedSubview(lscroll)
        aiSplit.addArrangedSubview(aiBox)
        // the lyrics absorb resizes, the AI panel keeps its height
        // holding must beat the panes' hugging, or layout snaps the divider back
        for v in [lscroll, aiBox, aiScroll] as [NSView] {
            v.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        }
        aiSplit.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 0)
        aiSplit.setHoldingPriority(NSLayoutConstraint.Priority(270), forSubviewAt: 1)
        aiSplit.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        NotificationCenter.default.addObserver(self, selector: #selector(aiSplitResized),
            name: NSSplitView.didResizeSubviewsNotification, object: aiSplit)

        aiStatus = NSTextField(labelWithString: "")
        aiStatus.font = .systemFont(ofSize: 10)
        aiStatus.textColor = .secondaryLabelColor
        aiStatus.lineBreakMode = .byTruncatingTail
        aiStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let modeTitles = ["💡 Тлумачення", "🌐 Переклад", "💬 Питання"]
        let modeTips = ["Тлумачення пісні (songmeanings + веб). Ще раз — сховати",
                        "Переклад тексту українською (+ переклад кожного слова — клікни слово в ліриці). Ще раз — сховати",
                        "Питання про пісню, історія зберігається. Ще раз — сховати"]
        for (i, t) in modeTitles.enumerated() {
            let b = NSButton(title: t, target: self, action: #selector(aiModeClicked(_:)))
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.setButtonType(.pushOnPushOff)
            b.tag = i
            b.toolTip = modeTips[i]
            b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            aiModeButtons.append(b)
        }
        let aiModeRow = NSStackView(views: aiModeButtons)
        aiModeRow.spacing = 4
        aiModeRow.setClippingResistancePriority(.defaultLow, for: .horizontal)

        let lyricsPane = NSStackView(views: [lyricsHeader, aiSplit, aiStatus, aiModeRow])
        self.lyricsPane = lyricsPane
        for v in [aiSplit, aiStatus, aiModeRow] as [NSView] {
            v.widthAnchor.constraint(equalTo: lyricsPane.widthAnchor).isActive = true
        }
        aiStatus.setContentHuggingPriority(.required, for: .vertical)
        aiModeRow.setHuggingPriority(.required, for: .vertical)   // NSStackView: not *content* hugging
        lyricsPane.orientation = .vertical
        lyricsPane.alignment = .leading
        lyricsPane.spacing = 4
        // .fill: the splitter takes ALL the height left by header/status/buttons
        // (default gravity areas left it at its fitting size → the divider
        // resized the whole block instead of moving between lyrics and AI)
        lyricsPane.distribution = .fill
        // a .fill stack hugs its content at 250 — it must not pull the whole
        // column shorter (that stretched the "Грає" row instead)
        lyricsPane.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        aiSplit.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        lyricsHeader.widthAnchor.constraint(equalTo: lyricsPane.widthAnchor).isActive = true
        let minLyrH = lscroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 60)
        minLyrH.priority = NSLayoutConstraint.Priority(999)
        minLyrH.isActive = true
        lyricsHeader.setContentHuggingPriority(.required, for: .vertical)
        lyricsSplit.addArrangedSubview(lyricsPane)
        // dragging one divider must not shove the other panes around:
        // the tree keeps its width, playlist and lyrics trade space
        // Holding priorities must beat the panes' content hugging (250), or
        // autolayout squeezes a pane back to nothing after a drag. Lowest
        // holder (playlist) absorbs window resizes; tree and lyrics keep size.
        lyricsSplit.setHoldingPriority(NSLayoutConstraint.Priority(290), forSubviewAt: 0)
        lyricsSplit.setHoldingPriority(NSLayoutConstraint.Priority(270), forSubviewAt: 1)
        lyricsSplit.setHoldingPriority(NSLayoutConstraint.Priority(280), forSubviewAt: 2)
        // minimum widths: no pane can be dragged/squeezed shut
        let minTree = treePane.widthAnchor.constraint(greaterThanOrEqualToConstant: 120)
        let minList = playlistPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 260)
        let minLyr = lyricsPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 240)
        for c in [minTree, minList, minLyr] { c.priority = NSLayoutConstraint.Priority(999); c.isActive = true }
        lyricsMinWidth = minLyr
        treeScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        treeScroll.setContentCompressionResistancePriority(.required, for: .vertical)
        content.addSubview(lyricsSplit)

        // transport
        playButton = NSButton(title: "▶", target: self, action: #selector(togglePlay))
        playButton.bezelStyle = .rounded
        let prev = NSButton(title: "⏮", target: self, action: #selector(prevTrack))
        prev.bezelStyle = .rounded
        let next = NSButton(title: "⏭", target: self, action: #selector(nextTrack))
        next.bezelStyle = .rounded
        loveButton = NSButton(title: "♡", target: self, action: #selector(toggleLove))
        loveButton.bezelStyle = .rounded
        loveButton.toolTip = "Лайк на Last.fm"
        // playback order + stop-after-current dropdowns (bottom row, right side)
        orderPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        orderPopup.controlSize = .small
        orderPopup.font = .systemFont(ofSize: 11)
        orderPopup.addItems(withTitles: ["▶ По-порядку", "🔀 Рандом", "⏹ Стоп після кожного трека"])
        orderPopup.target = self
        orderPopup.action = #selector(orderChanged)
        orderPopup.toolTip = "Порядок відтворення / зупинка після кожного треку"
        orderPopup.widthAnchor.constraint(equalToConstant: 125).isActive = true
        orderPopup.selectItem(at: Config.shared.stopAfterMode == "always" ? 2
                             : (Config.shared.shuffle ? 1 : 0))
        stopOnceButton = NSButton(title: "⏹", target: self,
                                  action: #selector(stopOnceToggled))
        stopOnceButton.bezelStyle = .rounded
        stopOnceButton.setButtonType(.pushOnPushOff)   // stays pressed while armed
        stopOnceButton.toolTip = "⏹ Стоп після поточного треку (відтиснеться сама після завершення)"
        randomButton = NSButton(title: "🎲", target: self, action: #selector(jumpToRandom))
        randomButton.bezelStyle = .rounded
        randomButton.toolTip = "Перейти до випадкового треку з поточного списку"
        lyricsButton = NSButton(title: "🗒️", target: self, action: #selector(toggleLyrics))
        lyricsButton.bezelStyle = .rounded
        lyricsButton.setButtonType(.pushOnPushOff)   // stays visually pressed while pane is open
        lyricsButton.toolTip = "Тексти пісень (Cmd+L)"

        seekSlider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: self, action: #selector(seeked))
        seekSlider.isContinuous = true
        timeLabel = NSTextField(labelWithString: "0:00 / 0:00")
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        volSlider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: self, action: #selector(volChanged))
        volSlider.isContinuous = true
        volSlider.controlSize = .small

        nowLabel = NSButton(title: "—", target: self, action: #selector(revealNowPlaying))
        nowLabel.isBordered = false
        nowLabel.bezelStyle = .inline
        nowLabel.font = .systemFont(ofSize: 11)
        nowLabel.contentTintColor = .secondaryLabelColor
        nowLabel.cell?.lineBreakMode = .byTruncatingMiddle
        nowLabel.toolTip = "Клік — знайти та виділити цей трек у плейлисті"
        nowLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [prev, playButton, next, loveButton,
                                        randomButton, stopOnceButton,
                                        seekSlider, timeLabel, orderPopup,
                                        NSView(), lyricsButton])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.setHuggingPriority(.defaultLow, for: .horizontal)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        sshButton = NSButton(title: "⚠️ SSH", target: self, action: #selector(sshReconnect))
        sshButton.translatesAutoresizingMaskIntoConstraints = false
        sshButton.bezelStyle = .inline
        sshButton.font = .systemFont(ofSize: 11)
        sshButton.toolTip = "SSH-з'єднання з сервером (клік = реконект)"
        let nowStack = NSStackView(views: [NSTextField(labelWithString: "Грає:"), nowLabel])
        let volIcon = NSTextField(labelWithString: "🔊")
        volIcon.font = .systemFont(ofSize: 11)
        let volStack = NSStackView(views: [volIcon, volSlider])   // volume lives in the
        volStack.orientation = .horizontal                        // "Грає" row, like the
        volStack.translatesAutoresizingMaskIntoConstraints = false    // connection status
        content.addSubview(sshButton)
        content.addSubview(volStack)
        nowStack.orientation = .horizontal
        nowStack.translatesAutoresizingMaskIntoConstraints = false
        nowStack.setHuggingPriority(.required, for: .vertical)   // one text line, never stretched
        content.addSubview(nowStack)

        NSLayoutConstraint.activate([
            lyricsSplit.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            lyricsSplit.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            lyricsSplit.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            lyricsSplit.bottomAnchor.constraint(equalTo: nowStack.topAnchor, constant: -8),
            nowStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            nowStack.bottomAnchor.constraint(equalTo: stack.topAnchor, constant: -8),
            sshButton.centerYAnchor.constraint(equalTo: nowStack.centerYAnchor),
            sshButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            volStack.centerYAnchor.constraint(equalTo: nowStack.centerYAnchor),
            volStack.trailingAnchor.constraint(equalTo: sshButton.leadingAnchor, constant: -14),
            nowStack.trailingAnchor.constraint(lessThanOrEqualTo: volStack.leadingAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            stack.heightAnchor.constraint(equalToConstant: 28),
            volSlider.widthAnchor.constraint(equalToConstant: 90),
            timeLabel.widthAnchor.constraint(equalToConstant: 100),
        ])

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // single click on a lyric word → popup with its translation (the
        // hidden per-word glossary that comes with the 🌐 translation)
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] ev in
            guard let self, ev.window == self.window, ev.clickCount == 1,
                  self.lyricsText.window != nil,
                  self.lyricsText.visibleRect.contains(self.lyricsText.convert(ev.locationInWindow, from: nil))
            else { return ev }
            let loc = ev.locationInWindow
            self.afterMouseUp { self.lyricsWordClicked(windowPoint: loc) }
            return ev
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard let self, ev.window == self.window else { return ev }
            // Qt-parity global-to-window shortcuts: these win over focused
            // text fields (window-wide QShortcuts behave the same in Qt)
            let ctrl = ev.modifierFlags.contains(.control)
            switch ev.keyCode {
            case 53: // Escape: clear search if it holds text, else minimize (Qt behavior)
                if !self.search.stringValue.isEmpty {
                    self.search.stringValue = ""
                    self.filterChanged()
                    return nil
                }
                if !self.treeSearch.stringValue.isEmpty {
                    self.treeSearch.stringValue = ""
                    self.treeFilterChanged()
                    return nil
                }
                self.window.miniaturize(nil); return nil
            case 99: // F3 = focus search
                self.window.makeFirstResponder(self.search)
                self.search.selectText(nil); return nil
            case 125 where ctrl: self.nextTrack(); return nil   // Ctrl+Down
            case 126 where ctrl: self.prevTrack(); return nil   // Ctrl+Up
            case 1 where ctrl:   // Ctrl+S = toggle stop-after-current
                self.stopOnceButton.state = self.stopOnceButton.state == .on ? .off : .on
                self.stopOnceToggled(); return nil
            case 120:    // F2 = tag editor even when search field has focus
                self.editTagsSelected(); return nil
            default: break
            }
            // typing in any text field (search, lyrics header): let keys through
            if self.window.firstResponder is NSText { return ev }
            if self.queue.handlesKey(ev) { return nil }
            if ev.keyCode == 36, let fi = self.filteredIndex(forRow: self.table.selectedRow) {
                self.playRow(fi); return nil
            }
            if ev.keyCode == 49 { self.togglePlay(); return nil }
            return ev
        }
    }

    // MARK: playback

    func wirePlayer() {
        player.onTime = { [weak self] cur, dur in
            guard let self else { return }
            if !self.scrubbing, dur > 0 { self.seekSlider.doubleValue = cur / dur }
            self.timeLabel.stringValue = "\(fmt(cur)) / \(fmt(dur))"
            self.lyricsTick(cur)
            // remote tracks often lack TLEN in tags — adopt the real duration
            // from the stream so scrobble thresholds work
            if self.queueIndex >= 0 && self.queueIndex < self.filtered.count,
               self.filtered[self.queueIndex].duration <= 0, dur > 0 {
                self.filtered[self.queueIndex].duration = dur
            }
            self.playedSeconds += 0.5
            if let t = self.currentTrack(), t.duration > 0,
               self.playedSeconds >= t.duration * 0.5 {
                self.scrobbleIfNeeded()
            }
        }
        player.onItemEnd = { [weak self] in
            print("onItemEnd fired")
            self?.scrobbleIfNeeded()
            guard let self else { return }
            let mode = Config.shared.stopAfterMode
            if mode == "once" || mode == "always" {
                if mode == "once" {
                    Config.shared.stopAfterMode = "off"
                    self.stopOnceButton.state = .off   // auto-release the button
                }
                self.player.av.pause()
                self.player.seek(0)
                self.playButton.title = "▶"
                self.seekSlider.doubleValue = 0
                if var info = MPNowPlayingInfoCenter.default().nowPlayingInfo {
                    info[MPNowPlayingInfoPropertyPlaybackRate] = 0.0
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
                }
                return
            }
            self.nextTrack()
        }
    }

    func currentTrack() -> Track? {
        queueIndex >= 0 && queueIndex < filtered.count ? filtered[queueIndex] : nil
    }

    func trackKey(_ t: Track) -> String { t.remotePath ?? t.url.path }

    /// Click on the 'Грає:' title: clear anything that could hide the current
    /// track, select its folder in the tree, then select + scroll to its row.
    @objc func revealNowPlaying() {
        let key = currentPlayingKey ?? (queueIndex >= 0 && queueIndex < filtered.count
            ? trackKey(filtered[queueIndex]) : nil)
        guard let key else { return }
        // Already visible in the current view (e.g. whole library shown):
        // just select + scroll, don't touch search or the tree/folder filter.
        if let fi = filtered.firstIndex(where: { trackKey($0) == key }),
           let row = row(forFilteredIndex: fi) {
            selectAndRevealRow(row, fi: fi)
            return
        }
        if !search.stringValue.isEmpty {
            search.stringValue = ""
            applyFilter()
            if let fi = filtered.firstIndex(where: { trackKey($0) == key }),
               let row = row(forFilteredIndex: fi) {
                selectAndRevealRow(row, fi: fi)
                return
            }
        }
        locateCurrentFolder()   // selects tree node → folderFilter → applyFilter
        guard let fi = filtered.firstIndex(where: { trackKey($0) == key }) else { return }
        if let row = row(forFilteredIndex: fi) { selectAndRevealRow(row, fi: fi) }
    }

    func row(forFilteredIndex fi: Int) -> Int? {
        rows.firstIndex { item in
            if case .track(let i) = item, i == fi { return true }
            return false
        }
    }

    func selectAndRevealRow(_ row: Int, fi: Int) {
        queueIndex = fi
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
        window.makeFirstResponder(table)
    }

    func playRow(_ row: Int) {
        guard row >= 0, row < filtered.count else { return }
        scrobbleIfNeeded()
        queueIndex = row
        var t = filtered[row]
        if t.isRemote, let rp = t.remotePath, let host = remoteHost(for: rp) {
            t.url = StreamProxy.shared.url(for: host, path: rp)
            filtered[row] = t
        }
        player.play(t)
        currentPlayingPath = t.dirPath
        currentPlayingKey = trackKey(t)
        playStartTime = Date()
        playedSeconds = 0
        Config.shared.lastTrackKey = trackKey(t)
        Config.shared.lastTrackPos = 0
        playButton.title = "⏸"
        updateNowPlaying(t)
        startLyrics(for: t)
        refreshLastFM(for: t)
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
        if player.av.currentItem == nil {
            playRow(filteredIndex(forRow: table.selectedRow) ?? 0); return
        }
        player.toggle()
        playButton.title = player.isPlaying ? "⏸" : "▶"
        if !player.isPlaying { scrobbleIfNeeded() }
        if var info = MPNowPlayingInfoCenter.default().nowPlayingInfo {
            info[MPNowPlayingInfoPropertyPlaybackRate] = player.isPlaying ? 1.0 : 0.0
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
    }

    @objc func nextTrack() { playRelative(1) }
    @objc func prevTrack() { playRelative(-1) }

    @objc func orderChanged() {
        let idx = orderPopup.indexOfSelectedItem
        if idx == 2 {
            Config.shared.stopAfterMode = "always"
            stopOnceButton?.state = .off
        } else {
            if Config.shared.stopAfterMode == "always" { Config.shared.stopAfterMode = "off" }
            Config.shared.shuffle = idx == 1
        }
    }

    @objc func stopOnceToggled() {
        if stopOnceButton.state == .on {
            Config.shared.stopAfterMode = "once"
            if orderPopup.indexOfSelectedItem == 2 {
                Config.shared.stopAfterMode = "once"
                orderPopup.selectItem(at: Config.shared.shuffle ? 1 : 0)
            }
        } else {
            if Config.shared.stopAfterMode == "once" { Config.shared.stopAfterMode = "off" }
        }
    }

    // MARK: session restore
    private var sessionRestored = false

    func dividerPos(_ split: NSSplitView, _ i: Int) -> Double {
        guard split.subviews.count > i + 1 else { return 0 }
        return Double(split.subviews[i + 1].frame.minX)
    }

    func restoreSession() {
        // wait for real data: scan start fires onUpdated with an empty list
        guard !sessionRestored, !filtered.isEmpty else { return }
        sessionRestored = true
        flushAINotes()
        restoreQueue()
        let c = Config.shared
        // folder filter that was active
        if !c.folderFilterPath.isEmpty {
            folderFilter = c.folderFilterPath
            applyFilter()
        }
        // track that was playing (queue slot + seek position)
        let key = c.lastTrackKey
        if !key.isEmpty, let fi = filtered.firstIndex(where: { trackKey($0) == key }) {
            queueIndex = fi
            let pos = c.lastTrackPos
            let dur = filtered[fi].duration
            if pos > 0, dur > 0 {
                seekSlider.doubleValue = pos / dur
                timeLabel.stringValue = "\(fmt(pos)) / \(fmt(dur))"
            }
        }
        // selected row (may differ from the playing one)
        let selKey = c.selectedTrackKey.isEmpty ? c.lastTrackKey : c.selectedTrackKey
        // scroll, selection and tree state must land after every rebuild
        // in this cycle (scan fires onUpdated twice: partial + sorted)
        let savedY = c.playlistScrollY
        let ff = c.folderFilterPath
        let tf = c.treeFilterText
        let exp = c.treeExpanded
        DispatchQueue.main.async {
            // tree first: its selection handler re-filters the table,
            // so the table selection must happen after it
            for p in exp {
                for n in self.treeChain(to: p) { self.outline.expandItem(n) }
            }
            if !ff.isEmpty, let n = self.treeChain(to: ff).last {
                let row = self.outline.row(forItem: n)
                if row >= 0 {
                    self.outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    self.outline.scrollRowToVisible(row)
                }
            }
            var selRow = -1
            if !selKey.isEmpty, let sfi = self.filtered.firstIndex(where: { self.trackKey($0) == selKey }),
               let r = self.row(forFilteredIndex: sfi) {
                selRow = r
                self.table.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
            }
            if savedY > 0 {
                self.playlistScroll.contentView.scroll(to: NSPoint(x: 0, y: savedY))
                self.playlistScroll.reflectScrolledClipView(self.playlistScroll.contentView)
            } else if selRow >= 0 {
                self.table.scrollRowToVisible(selRow)
            }
            if !tf.isEmpty {
                self.treeSearch.stringValue = tf
                self.treeFilterChanged()
            }
        }
    }

    @objc func jumpToRandom() {
        guard !filtered.isEmpty else { return }
        let fi = Int.random(in: 0..<filtered.count)
        playRow(fi)
    }

    func playRelative(_ delta: Int) {
        if delta > 0, let q = queue.pop() { playQueued(q); return }
        guard !filtered.isEmpty else { return }
        if delta < 0, player.av.currentTime().seconds > 3 { player.seek(0); return }
        if Config.shared.shuffle && delta > 0 {
            queueIndex = Int.random(in: 0..<filtered.count)
        } else {
            queueIndex = min(max(queueIndex + delta, 0), filtered.count - 1)
        }
        playRow(queueIndex)
    }

    @objc func seeked() {
        let dur = CMTimeGetSeconds(player.av.currentItem?.duration ?? .zero)
        if dur.isFinite, dur > 0 {
            player.seek(seekSlider.doubleValue * dur)
            Config.shared.lastTrackPos = seekSlider.doubleValue * dur
        }
    }

    @objc func volChanged() { player.volume = Float(volSlider.doubleValue) }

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
        table?.reloadData()
        LastFM.shared.scrobble(artist: t.artist, title: t.title, album: t.album, start: start)
    }

    func refreshLastFM(for t: Track) {
        loveButton.title = t.loved == true ? "♥" : "♡"
        loveButton.isEnabled = LastFM.shared.isEnabled && !t.artist.isEmpty
        guard LastFM.shared.isEnabled, !t.artist.isEmpty else { return }
        Task {
            if let info = await LastFM.shared.info(for: t) {
                // re-locate the track by identity: `filtered` may have been
                // rebuilt (search/filter/rescan) while the fetch was in flight
                var matched = -1
                for i in self.filtered.indices
                where self.filtered[i].url == t.url && self.filtered[i].remotePath == t.remotePath {
                    self.filtered[i].playcount = info.playcount
                    self.filtered[i].loved = info.loved
                    matched = i
                }
                self.loveButton.title = info.loved ? "♥" : "♡"
                if matched >= 0, matched == self.queueIndex { self.updateNowPlaying(self.filtered[matched]) }
                self.table.reloadData()
            }
        }
    }

    @objc func toggleLove() {
        guard let t = currentTrack(), queueIndex >= 0 else { return }
        loveTrack(t)
    }

    func loveTrack(_ t: Track) {
        let target = !(t.loved ?? false)
        LastFM.shared.setLoved(t, loved: target) { [weak self] ok in
            guard let self, ok else { return }
            var matched = -1
            for i in self.filtered.indices
            where self.filtered[i].url == t.url && self.filtered[i].remotePath == t.remotePath {
                self.filtered[i].loved = target
                matched = i
            }
            if matched >= 0, matched == self.queueIndex {
                self.loveButton.title = target ? "♥" : "♡"
                self.updateNowPlaying(self.filtered[matched])
            }
            self.table.reloadData()
        }
    }

    // MARK: context menu / F2 — tags, properties, love

    var ctxEditItem: NSMenuItem?
    var ctxQueueItem: NSMenuItem?
    var ctxPropsItem: NSMenuItem?
    var ctxLoveItem: NSMenuItem?
    var ctxDeleteItem: NSMenuItem?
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

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === headerMenu {
            groupsHdrItem?.state = Config.shared.showGroups ? .on : .off
            return
        }
        if menu === treeMenu {
            let row = outline.clickedRow
            treeMenuNode = row >= 0 ? outline.item(atRow: row) as? FolderNode : nil
            if let n = treeMenuNode, !treeRoots.contains(where: { $0.path == n.path }) {
                treeRescanItem?.title = "Рескан папки: \(n.name)"
                treeDeleteItem?.isEnabled = true
            } else {
                treeRescanItem?.title = "Рескан бібліотеки"
                treeDeleteItem?.isEnabled = false   // library root: not deletable
            }
            return
        }
        let has = ctxTrack() != nil
        ctxEditItem?.isEnabled = has
        ctxQueueItem?.isEnabled = has
        ctxPropsItem?.isEnabled = has
        ctxLoveItem?.isEnabled = has && LastFM.shared.isEnabled
        ctxDeleteItem?.isEnabled = has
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
        if let pk = playingKey, let qi = filtered.firstIndex(where: { trackKey($0) == pk }) {
            queueIndex = qi
            if pk == key {
                updateNowPlaying(filtered[qi])
                loveButton.title = filtered[qi].loved == true ? "♥" : "♡"
            }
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
            if i == queueIndex {
                loveButton.title = loved == true ? "♥" : "♡"
                updateNowPlaying(filtered[i])
            }
        }
        table.reloadData()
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
            self.table.reloadData()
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
        lyricsText.string = Config.shared.lyricsEnabled ? "…" : ""
        lyricsHeader.stringValue = t.artist.isEmpty ? t.title : "\(t.artist) — \(t.title)"
        aiSongChanged(artist: t.artist, title: t.title, track: t)
        flushAINotes()   // the previous track is free now → write its tags
        guard !t.artist.isEmpty else { return }
        let dur = player.duration > 0 ? player.duration : t.duration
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

    @objc func aiModeClicked(_ b: NSButton) {
        let kind = LyricsAI.Kind.allCases[b.tag]
        if aiMode == kind {
            aiMode = nil            // 2nd press on the open one → hide
        } else {
            aiMode = kind
            ensureNote(kind, generate: kind != .chat)
        }
        applyAIMode()
    }

    func applyAIMode() {
        let mode = aiMode
        for (i, b) in aiModeButtons.enumerated() {
            b.state = mode == LyricsAI.Kind.allCases[i] ? .on : .off
        }
        let show = mode != nil
        let side = mode.map { Config.shared.aiSideBySide($0.rawValue) } ?? false
        if aiSplit.isVertical != side {
            aiSplit.isVertical = side
            aiSplit.adjustSubviews()
        }
        aiLayoutButton.title = side ? "⇅" : "⇆"
        aiLayoutButton.toolTip = side ? "Поставити панель під текстом пісні (для цього режиму)"
                                      : "Поставити панель поруч із текстом пісні (для цього режиму)"
        aiBox.isHidden = !show
        aiBoxMinHeight?.isActive = show && !side
        aiBoxMinWidth?.isActive = show && side
        aiLyricsMinWidth?.isActive = show && side
        aiStatus.stringValue = ""
        renderAI()
        if show { placeAISplit() }
        if mode == .chat { window.makeFirstResponder(aiInput) }
    }

    func placeAISplit(attempt: Int = 0) {
        DispatchQueue.main.async { [self] in
            let side = aiSplit.isVertical
            let H = side ? aiSplit.bounds.width : aiSplit.bounds.height
            guard aiMode != nil, lyricsVisible else { return }
            // before the first real layout the split is tiny — try again shortly
            guard H > 200 else {
                if attempt < 20 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.placeAISplit(attempt: attempt + 1) }
                }
                return
            }
            let t = aiSplit.dividerThickness
            let h = side
                ? min(max(Config.shared.aiPanelWidth > 0 ? Config.shared.aiPanelWidth : (H - t) / 2, 140), H - 140 - t)
                : min(max(Config.shared.aiPanelHeight, 80), H - 60 - t)
            aiPlacing = true
            aiSplit.setPosition(H - h - t, ofDividerAt: 0)
            aiPlacing = false
        }
    }

    @objc func aiSplitResized(_ n: Notification) {
        // only a real drag by the user is remembered (never layout passes)
        let ev = NSApp.currentEvent?.type
        guard !aiPlacing, ev == .leftMouseDragged || ev == .leftMouseUp,
              aiMode != nil, !aiBox.isHidden, lyricsVisible else { return }
        if aiSplit.isVertical {
            guard aiSplit.bounds.width > 200, aiBox.frame.width >= 140 else { return }
            Config.shared.aiPanelWidth = Double(aiBox.frame.width)
        } else {
            guard aiSplit.bounds.height > 200, aiBox.frame.height >= 80 else { return }
            Config.shared.aiPanelHeight = Double(aiBox.frame.height)
        }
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

    func renderAI() {
        guard let mode = aiMode, aiAnswer != nil else { return }
        let chat = mode == .chat
        aiInput.isHidden = !chat
        aiClearButton.isHidden = !chat
        aiGenButton.isHidden = chat
        aiAnswer.string = ""
        let key = aiSong.map { mode.rawValue + "|" + $0.key } ?? ""
        let running = aiRunning.contains(key)
        if chat {
            let h = aiNotes[.chat] ?? ""
            aiClearButton.isEnabled = !h.isEmpty
            for line in h.components(separatedBy: "\n") {
                if line.hasPrefix("▸ ") { aiAppend("\n" + line + "\n", bold: true) }
                else { aiAppend(line + "\n", bold: false) }
            }
            if let q = aiChatPending { aiAppend("\n▸ \(q)\n", bold: true); aiAppend("…\n", bold: false) }
            if h.isEmpty && aiChatPending == nil {
                aiAppend("Спитай що завгодно про цю пісню. Історія питань зберігається (і в тег файлу).\n", bold: true)
            }
            aiAnswer.scrollToEndOfDocument(nil)
            return
        }
        let note = aiNotes[mode] ?? ""
        aiTransLines = 0
        aiGenButton.title = note.isEmpty ? "✨ Згенерувати" : "↻ Заново"
        if mode == .translation, !note.isEmpty {
            let t = Self.splitTranslation(note)
            aiTransLines = t.lines.count
            if let ts = aiAnswer.textStorage {
                ts.append(NSAttributedString(string: t.lines.joined(separator: "\n") + "\n", attributes: [
                    .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]))
            }
            if !t.notes.isEmpty { aiAppend("\n" + t.notes + "\n", bold: false) }
            // the hidden word glossary that comes with the translation
            let wordsRunning = aiSong.map { aiRunning.contains(LyricsAI.Kind.words.rawValue + "|" + $0.key) } ?? false
            if wordsRunning {
                aiAppend("\n⏳ складаю послівний переклад…\n", bold: true)
            } else if aiNotes[.words]?.isEmpty == false {
                aiAppend("\n📖 Послівний переклад є — клікни слово в тексті пісні.\n", bold: false)
            } else {
                aiAppend("\nПослівного перекладу ще немає (з'явиться разом із перекладом).\n", bold: false)
            }
            aiAnswer.scrollToBeginningOfDocument(nil)
            if lastLyricsIdx >= 0 { highlightTranslationLine(lastLyricsIdx) }
            return
        }
        aiGenButton.isEnabled = !running && aiSong?.title.isEmpty == false
        if !note.isEmpty {
            aiAppend(note + "\n", bold: false)
        } else if running {
            aiAppend("claude працює… (результат збережеться)\n", bold: true)
        } else {
            aiAppend((mode == .translation ? "Перекладу" : "Тлумачення")
                     + " для цієї пісні ще немає — «✨ Згенерувати».\n", bold: true)
        }
        aiAnswer.scrollToBeginningOfDocument(nil)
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
            .font: bold ? NSFont.systemFont(ofSize: 12, weight: .semibold) : NSFont.systemFont(ofSize: 12),
            .foregroundColor: bold ? NSColor.secondaryLabelColor : NSColor.labelColor,
        ]
        var piece = NSAttributedString(string: text, attributes: base)
        // light markdown (bold/italic/links) from the model, keeping line breaks
        if !bold, let md = try? NSAttributedString(
            markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            let m = NSMutableAttributedString(attributedString: md)
            m.enumerateAttributes(in: NSRange(location: 0, length: m.length)) { attrs, r, _ in
                var f = NSFont.systemFont(ofSize: 12)
                if let intent = attrs[.inlinePresentationIntent] as? Int {
                    let pi = InlinePresentationIntent(rawValue: UInt(intent))
                    if pi.contains(.stronglyEmphasized) { f = .systemFont(ofSize: 12, weight: .bold) }
                    if pi.contains(.emphasized) {
                        f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask)
                    }
                }
                m.addAttributes([.font: f, .foregroundColor: NSColor.labelColor], range: r)
            }
            piece = m
        }
        ts.append(piece)
        aiAnswer.scrollToEndOfDocument(nil)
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
        lyricsText.string = "…"
        window.makeFirstResponder(lyricsText)
        Task {
            let r = await resolveLyrics(artist: a, title: b, album: "",
                                        duration: player.duration)
            guard seq == lyricsReqSeq else { return }
            currentLyrics = r
            renderLyrics(r)
        }
    }

    func renderLyrics(_ r: LyricsResult?) {
        lastLyricsIdx = -1
        guard let r else {
            lyricsText.string = "— нічого не знайшов —"
            return
        }
        let src = "\n\n— \(r.source) —"
        if !r.synced.isEmpty {
            lyricsText.string = r.synced.map(\.text).joined(separator: "\n") + src
            // dim base: the active line gets highlighted by lyricsTick
            if let ts = lyricsText.textStorage {
                ts.setAttributes([
                    .font: NSFont.systemFont(ofSize: 14),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ], range: NSRange(location: 0, length: ts.length))
            }
        } else {
            lyricsText.string = (r.plain ?? "") + src
        }
    }

    func lyricsTick(_ cur: TimeInterval) {
        guard let r = currentLyrics, !r.synced.isEmpty, lyricsVisible else { return }
        let idx = max(0, r.synced.lastIndex { $0.time <= cur } ?? 0)
        guard idx != lastLyricsIdx else { return }
        lastLyricsIdx = idx
        highlightLyricsLine(idx)
        highlightTranslationLine(idx)   // translation pane follows playback too
    }

    // MARK: word popup (click a lyric word → its translation)

    /// run `f` once the mouse button is up (NSTextView tracks the click in its own loop)
    func afterMouseUp(_ f: @escaping () -> Void, tries: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            if NSEvent.pressedMouseButtons & 1 != 0, tries < 300 { self.afterMouseUp(f, tries: tries + 1) }
            else { f() }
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

    func lyricsWordClicked(windowPoint: NSPoint) {
        guard lyricsVisible, lyricsText.selectedRange().length == 0,
              let lm = lyricsText.layoutManager, let tc = lyricsText.textContainer,
              let song = aiSong, !song.title.isEmpty else { return }
        var p = lyricsText.convert(windowPoint, from: nil)
        p.x -= lyricsText.textContainerOrigin.x
        p.y -= lyricsText.textContainerOrigin.y
        let gi = lm.glyphIndex(for: p, in: tc, fractionOfDistanceThroughGlyph: nil)
        guard gi < lm.numberOfGlyphs,
              lm.boundingRect(forGlyphRange: NSRange(location: gi, length: 1), in: tc).insetBy(dx: -1, dy: -1).contains(p)
        else { return }
        let ns = lyricsText.string as NSString
        let ci = lm.characterIndexForGlyph(at: gi)
        guard Self.lineIndex(ns, at: ci) < lyricLineCount(), let wr = Self.wordRange(ns, at: ci) else { return }
        wordPopWord = ns.substring(with: wr)
        Task { @MainActor in
            // the translation (and its glossary) may still only be in the file's tag
            if aiNotes[.translation]?.isEmpty != false || aiNotes[.words]?.isEmpty != false {
                await loadTagNotes(song)
            }
            guard aiSong?.key == song.key else { return }
            let hasTranslation = aiNotes[.translation]?.isEmpty == false
            // older translations came without a glossary — make it now, once
            if hasTranslation, aiNotes[.words]?.isEmpty != false { generateNote(.words) }
            showWordPopup(range: wr, hasTranslation: hasTranslation)
        }
    }

    func wordPopupText() -> (head: String, body: String) {
        let w = wordPopWord
        guard let song = aiSong else { return (w, "") }
        if let g = aiNotes[.words], !g.isEmpty {
            if wordsDict.src != g { wordsDict = (g, LyricsAI.parseWords(g)) }
            return (w, Self.wordTranslation(w, in: wordsDict.dict) ?? "— у словнику цієї пісні немає")
        }
        if aiRunning.contains(LyricsAI.Kind.words.rawValue + "|" + song.key) { return (w, "⏳ claude складає словник слів…") }
        if aiNotes[.translation]?.isEmpty != false { return (w, "Спершу зроби 🌐 Переклад — з ним з'явиться й переклад кожного слова.") }
        return (w, "словника немає (див. статус під лірикою)")
    }

    func showWordPopup(range: NSRange, hasTranslation: Bool) {
        guard let lm = lyricsText.layoutManager, let tc = lyricsText.textContainer else { return }
        wordPopover?.close()
        let label = NSTextField(wrappingLabelWithString: "")
        label.preferredMaxLayoutWidth = 280
        label.isSelectable = true
        let vc = NSViewController()
        let box = NSView()
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 280),
        ])
        vc.view = box
        wordPopLabel = label
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = vc
        wordPopover = pop
        refreshWordPopup()
        let glyphs = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var rect = lm.boundingRect(forGlyphRange: glyphs, in: tc)
        rect.origin.x += lyricsText.textContainerOrigin.x
        rect.origin.y += lyricsText.textContainerOrigin.y
        pop.show(relativeTo: rect, of: lyricsText, preferredEdge: .maxY)
    }

    /// popup text (also when the glossary arrives while it is open)
    func refreshWordPopup() {
        guard let label = wordPopLabel, wordPopover != nil else { return }
        let t = wordPopupText()
        let s = NSMutableAttributedString(string: t.head + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor])
        s.append(NSAttributedString(string: t.body, attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]))
        label.attributedStringValue = s
        if let v = wordPopover?.contentViewController?.view {
            v.layoutSubtreeIfNeeded()
            wordPopover?.contentSize = v.fittingSize
        }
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

    func scrollToCenter(_ tv: NSTextView, _ range: NSRange) {
        guard let lm = tv.layoutManager, let container = tv.textContainer,
              let clip = tv.enclosingScrollView?.contentView else { return }
        let glyphs = lm.glyphRange(forCharacterRange: NSRange(location: range.location, length: max(1, range.length)),
                                   actualCharacterRange: nil)
        let rect = lm.boundingRect(forGlyphRange: glyphs, in: container)
        let maxY = max(0, tv.frame.height - clip.bounds.height)
        let y = min(max(0, rect.midY + tv.textContainerInset.height - clip.bounds.height / 2), maxY)
        clip.scroll(NSPoint(x: 0, y: y))
        tv.enclosingScrollView?.reflectScrolledClipView(clip)
    }

    func lyricLineCount() -> Int {
        guard let r = currentLyrics else { return 0 }
        return r.synced.isEmpty ? (r.plain ?? "").components(separatedBy: "\n").count : r.synced.count
    }

    func currentLyricLines() -> [String]? {
        guard let r = currentLyrics else { return nil }
        if !r.synced.isEmpty { return r.synced.map(\.text) }
        return r.plain.map { $0.components(separatedBy: "\n") }
    }

    /// dim the lyrics, bold the i-th line, center it
    func highlightLyricsLine(_ i: Int) {
        guard i >= 0, i < lyricLineCount(), let ts = lyricsText.textStorage,
              let r = Self.lineRange(ts.string as NSString, line: i) else { return }
        ts.setAttributes([.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.secondaryLabelColor],
                         range: NSRange(location: 0, length: ts.length))
        ts.addAttributes([.font: NSFont.systemFont(ofSize: 15, weight: .semibold),
                          .foregroundColor: NSColor.labelColor], range: r)
        scrollToCenter(lyricsText, r)
    }

    /// same for the translation pane (only its aligned lines, notes untouched)
    func highlightTranslationLine(_ i: Int) {
        guard aiMode == .translation, i >= 0, i < aiTransLines, let ts = aiAnswer.textStorage else { return }
        let ns = ts.string as NSString
        guard let r = Self.lineRange(ns, line: i),
              let last = Self.lineRange(ns, line: aiTransLines - 1) else { return }
        let aligned = NSRange(location: 0, length: NSMaxRange(last))
        ts.addAttributes([.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor],
                         range: aligned)
        ts.addAttributes([.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                          .foregroundColor: NSColor.labelColor], range: r)
        scrollToCenter(aiAnswer, r)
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

    // MARK: media keys

    func wireMediaKeys() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.addTarget { _ in Task { @MainActor in self.player.av.play() }; return .success }
        cc.pauseCommand.addTarget { _ in Task { @MainActor in self.player.av.pause() }; return .success }
        cc.togglePlayPauseCommand.addTarget { _ in Task { @MainActor in self.togglePlay() }; return .success }
        cc.nextTrackCommand.addTarget { _ in Task { @MainActor in self.nextTrack() }; return .success }
        cc.previousTrackCommand.addTarget { _ in Task { @MainActor in self.prevTrack() }; return .success }
    }

    func updateNowPlaying(_ t: Track) {
        nowLabel.title = (t.loved == true ? "♥ " : "")
            + "\(t.artist.isEmpty ? "" : t.artist + " — ")\(t.title)"
        window.title = "\(t.title) — FooBar Swift"
        var info: [String: Any] = [
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
        if t.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = t.duration }
        if !t.title.isEmpty { info[MPMediaItemPropertyTitle] = t.title }
        if !t.artist.isEmpty { info[MPMediaItemPropertyArtist] = t.artist }
        if !t.album.isEmpty { info[MPMediaItemPropertyAlbumTitle] = t.album }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        // album art: async extract (AVAsset reads ID3 locally and over the
        // loopback proxy), attach only if this track is still the current one
        let trackURL = t.url
        ArtworkCache.shared.image(for: trackURL) { [weak self] img in
            print("artwork: " + (img == nil ? "none" : "OK \(img!.size)") + " for \(trackURL.lastPathComponent)")
            guard let self, let img,
                  self.queueIndex >= 0, self.queueIndex < self.filtered.count,
                  self.filtered[self.queueIndex].url == trackURL,
                  var info = MPNowPlayingInfoCenter.default().nowPlayingInfo,
                  info[MPMediaItemPropertyArtwork] == nil else { return }
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
        if LastFM.shared.isEnabled, !t.artist.isEmpty {
            LastFM.shared.updateNowPlaying(artist: t.artist, title: t.title)
        }
    }

    // MARK: table

    @objc func filterChanged() { applyFilter() }

    @objc func toggleGroups() {
        Config.shared.showGroups.toggle()
        applyFilter()
    }

    func applyFilter() {
        let q = search.stringValue.lowercased()
        let ff = folderFilter
        filtered = lib.tracks.filter { t in
            if let ff = ff, t.dirPath != ff && !t.dirPath.hasPrefix(ff + "/") { return false }
            if q.isEmpty { return true }
            return t.title.lowercased().contains(q) || t.artist.lowercased().contains(q)
                || t.album.lowercased().contains(q)
        }
        if let key = sortKey {
            filtered.sort { a, b in
                let va: String, vb: String
                switch key {
                case "artist": va = a.artist; vb = b.artist
                case "album":  va = a.album;  vb = b.album
                case "path":   va = a.fullPath; vb = b.fullPath
                case "plays":  va = String(format: "%09d", a.playcount ?? -1)
                              vb = String(format: "%09d", b.playcount ?? -1)
                case "love":   va = a.loved == true ? "1" : "0"
                              vb = b.loved == true ? "1" : "0"
                default:       va = a.title;  vb = b.title
                }
                let c = va.localizedCaseInsensitiveCompare(vb)
                return sortAsc ? c == .orderedAscending : c == .orderedDescending
            }
        } else {
            // default view: filename order by FULL path — identical order to
            // the folder tree; localizedStandardCompare keeps natural 01<02
            filtered.sort { a, b in
                a.fullPath.localizedStandardCompare(b.fullPath) == .orderedAscending
            }
        }
        rebuildRows()
        if rows.count > 12 {
            var dbg: [String] = []
            var heads: [String] = []
            for r in rows {
                switch r { case .header(let h): heads.append(h)
                           case .track(let i): if dbg.count < 8 { dbg.append("  t:" + filtered[i].title) } } }
            let dup = heads.count - Set(heads).count
            print("order: " + dbg.joined(separator: " | ") + " || headers=\(heads.count) dup=\(dup)")
        }
        print("filter: filtered=\(filtered.count) rows=\(rows.count)")
        table?.reloadData()
    }

    func rebuildRows() {
        rows = []
        guard Config.shared.showGroups else {
            rows = filtered.indices.map { RowItem.track($0) }
            return
        }
        // group headers are ALWAYS present, whatever the column sort is;
        // group order is always by full path, rows inside a group keep
        // the active sort order
        var groups: [String: [Int]] = [:]
        for (i, t) in filtered.enumerated() { groups[t.dirPath, default: []].append(i) }
        let dirs = groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for dir in dirs {
            let idxs = groups[dir]!
            rows.append(.header(filtered[idxs[0]].folder))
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

    func numberOfRows(in tv: NSTableView) -> Int { rows.count }

    // group headers are rendered as plain rows (isGroupRow would add AppKit's
    // section padding and make them look ~2 rows tall)
    func tableView(_ tv: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .header = rows[row] { return 18 }
        return 20
    }

    func tableView(_ tv: NSTableView, didClick col: NSTableColumn) {
        if sortKey == col.identifier.rawValue {
            if sortAsc { sortAsc = false }
            else { sortKey = nil; sortAsc = true }   // third click: back to folders
        } else {
            sortKey = col.identifier.rawValue
            sortAsc = true
        }
        Config.shared.sortKey = sortKey
        Config.shared.sortAsc = sortAsc
        for c in tv.tableColumns {
            c.sortDescriptorPrototype = NSSortDescriptor(key: c.identifier.rawValue,
                                                         ascending: sortAsc)
        }
        applyFilter()
    }

    func tableView(_ tv: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        if case .header(let folder) = rows[row] {
            guard col?.identifier.rawValue == "title" else { return nil }
            let id = NSUserInterfaceItemIdentifier("grouphdr")
            let tf = (tv.makeView(withIdentifier: id, owner: self) as? NSTextField) ?? {
                let t = NSTextField(labelWithString: "")
                t.identifier = id
                t.font = .systemFont(ofSize: 12, weight: .bold)
                t.textColor = .labelColor
                t.alignment = .center
                t.lineBreakMode = .byTruncatingMiddle
                return t
            }()
            tf.stringValue = folder
            return tf
        }
        guard let fi = filteredIndex(forRow: row), let id = col?.identifier.rawValue else { return nil }
        // hydrate last.fm state from the local cache without a network hit
        if filtered[fi].loved == nil, LastFM.shared.isEnabled, !filtered[fi].artist.isEmpty,
           let c = FmCache.shared.get(artist: filtered[fi].artist, title: filtered[fi].title) {
            filtered[fi].playcount = c.playcount
            filtered[fi].loved = c.loved
        }
        let t = filtered[fi]
        let text: String
        switch id {
        case "love": text = t.loved == true ? "♥" : ""
        case "title":
            let pos = queue.positions(of: trackKey(t), keyOf: trackKey)
            text = pos.isEmpty ? t.title : pos.map { "[\($0)]" }.joined() + " " + t.title
        case "artist": text = t.artist
        case "album": text = t.album
        case "dur": text = t.duration > 0 ? fmt(t.duration) : ""
        case "plays": text = (t.playcount ?? 0) > 0 ? String(t.playcount!) : ""
        case "path": text = t.fullPath
        default: text = ""
        }
        let cellId = NSUserInterfaceItemIdentifier("cell")
        let tf = (tv.makeView(withIdentifier: cellId, owner: self) as? NSTextField) ?? {
            let f = NSTextField(labelWithString: "")
            f.identifier = cellId
            f.lineBreakMode = .byTruncatingTail
            f.font = .systemFont(ofSize: 12)
            return f
        }()
        tf.stringValue = text
        return tf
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
            let label = (isRemote ? "🌐 " : "📁 ") + (rootPath as NSString).lastPathComponent
            let node = FolderNode(name: label, path: rootPath)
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
        treeRoots = roots
        outline.reloadData()
        for r in roots { outline.expandItem(r) }
        if !treeQuery.isEmpty { treeFilterChanged() }
    }

    // MARK: tree filter input

    @objc func treeFilterChanged() {
        let q = treeSearch.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        treeQuery = q
        if q.isEmpty {
            treeDisplayRoots = []
            outline.reloadData()
            for r in treeRoots { outline.expandItem(r) }
            return
        }
        treeDisplayRoots = treeRoots.compactMap { filterTree($0, q) }
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
    }

    /// keep node if its name matches (with full subtree) or any descendant matches (with the matching branches)
    func filterTree(_ n: FolderNode, _ q: String) -> FolderNode? {
        if n.name.lowercased().contains(q) {
            let c = FolderNode(name: n.name, path: n.path)
            fillClone(n, into: c)
            return c
        }
        let kept = n.children.compactMap { filterTree($0, q) }
        guard !kept.isEmpty else { return nil }
        let c = FolderNode(name: n.name, path: n.path)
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
    func outlineView(_ ov: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? FolderNode else { return nil }
        let id = NSUserInterfaceItemIdentifier("tnode")
        let tf = (ov.makeView(withIdentifier: id, owner: self) as? NSTextField) ?? {
            let t = NSTextField(labelWithString: "")
            t.identifier = id
            t.font = .systemFont(ofSize: 12)
            t.lineBreakMode = .byTruncatingMiddle
            return t
        }()
        tf.stringValue = n.name
        return tf
    }
    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard outline != nil, outline.selectedRow >= 0,
              let node = outline.item(atRow: outline.selectedRow) as? FolderNode else { return }
        folderFilter = node.path
        applyFilter()
    }

    @objc func clearFolderFilter() {
        folderFilter = nil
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

// click on a line in the lyrics or in the translation → highlight + scroll the
// matching line in both (paused or playing)
extension AppDelegate: NSTextViewDelegate {
    func textViewDidChangeSelection(_ n: Notification) {
        guard let tv = n.object as? NSTextView,
              let ev = NSApp.currentEvent?.type, ev == .leftMouseDown || ev == .leftMouseUp else { return }
        let ns = tv.string as NSString
        let i = Self.lineIndex(ns, at: tv.selectedRange().location)
        if tv === lyricsText {
            guard i < lyricLineCount() else { return }
            highlightLyricsLine(i)
            highlightTranslationLine(i)
        } else if tv === aiAnswer, aiMode == .translation, i < aiTransLines {
            highlightTranslationLine(i)
            highlightLyricsLine(i)
        }
    }
}
