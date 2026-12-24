// Main window: toolbar, three panes (library tree | playlist | lyrics + AI),
// player bar. Also everything about layout persistence and session restore:
// every pane size / toggle / position is saved as it changes, so a relaunch
// (or a kill) comes back exactly where it was.

import AppKit

enum UI {
    static func symbol(_ name: String, _ size: CGFloat = 14, _ weight: NSFont.Weight = .medium) -> NSImage {
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage()
        return img.withSymbolConfiguration(.init(pointSize: size, weight: weight)) ?? img
    }
}

extension NSToolbarItem.Identifier {
    static let fbTree = NSToolbarItem.Identifier("fb.tree")
    static let fbSearch = NSToolbarItem.Identifier("fb.search")
    static let fbFm = NSToolbarItem.Identifier("fb.fm")
    static let fbSsh = NSToolbarItem.Identifier("fb.ssh")
    static let fbLyrics = NSToolbarItem.Identifier("fb.lyrics")
}

extension AppDelegate: NSToolbarDelegate {
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        toolbarItems[id]
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.fbTree, .flexibleSpace, .fbSearch, .flexibleSpace, .fbFm, .fbSsh, .fbLyrics]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
}

extension AppDelegate {

    // MARK: launch / quit

    func launch() {
        AppDelegate.shared = self
        NSApp.setActivationPolicy(.regular)
        buildMenu()
        buildUI()
        wirePlayer()
        wireQueue()
        wireMediaKeys()

        // UI state first, so the very first filter pass already uses it
        let c = Config.shared
        player.macVolume = c.volume
        setupOutputs()
        sortKey = c.sortKey
        sortAsc = c.sortAsc
        updateSortIndicators()
        if !c.searchText.isEmpty { search.stringValue = c.searchText }
        syncModeButtons()
        treeVisible = c.treeVisible
        treePane.isHidden = !treeVisible
        setLyricsVisible(c.lyricsEnabled)
        applyAIMode()
        updateToggleItems()

        lib.onUpdated = { [weak self] in
            guard let self else { return }
            self.lib.hydrateStatsFromCache()
            self.buildTree()
            self.applyFilter()
            self.restoreSession()
        }
        SshMonitor.shared.onChange = { [weak self] in self?.updateSshStatus() }
        SshMonitor.shared.onReconnected = { [weak self] _ in self?.sshCameBack() }
        FmServer.shared.onStatus = { [weak self] in self?.updateFmStatus() }
        watchSshHosts()
        updateFmStatus()
        lib.scan()

        startFmSync()

        // the window is laid out now → dividers can be placed for real
        window.layoutIfNeeded()
        applyMainSplit()
        DispatchQueue.main.async { self.applyMainSplit(); if self.aiMode != nil { self.placeAISplit() } }

        // state is saved as it changes; this timer catches the rest (scroll, tree, position)
        sessionTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveSession() }
        }
        // `pkill` / logout send SIGTERM: quit the normal way so nothing is lost
        signal(SIGTERM, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        src.setEventHandler { NSApp.terminate(nil) }
        src.resume()
        termSource = src

        if let path = ProcessInfo.processInfo.environment["FBS_SNAPSHOT"] {
            let delay = Double(ProcessInfo.processInfo.environment["FBS_SNAPSHOT_DELAY"] ?? "") ?? 3
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.debugSnapshot(to: path) }
        }
        isReady = true
    }

    /// developer aid: render the window into a PNG (FBS_SNAPSHOT=/path.png)
    func debugSnapshot(to path: String) {
        if ProcessInfo.processInfo.environment["FBS_SNAPSHOT_WORD"] != nil, let r = firstLyricWordRange() {
            lyricsWordClicked(range: r)
        }
        if let n = Int(ProcessInfo.processInfo.environment["FBS_SNAPSHOT_SCROLL"] ?? "") {
            table.scrollRowToVisible(min(n, table.numberOfRows - 1))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            func shot(_ v: NSView, _ p: String) {
                guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: p))
            }
            if let root = self.window.contentView?.superview { shot(root, path) }
            if let pv = self.wordPopover?.contentViewController?.view, pv.window != nil {
                shot(pv, path.replacingOccurrences(of: ".png", with: "-popup.png"))
            }
            print("snapshot: split=\(self.lyricsSplit.subviews.map { Int($0.frame.width) }) hidden=\(self.lyricsSplit.subviews.map(\.isHidden)) ai=\(Int(self.aiBox.frame.width))x\(Int(self.aiBox.frame.height)) pos=\(Int(self.player.position)) playing=\(self.player.isPlaying) popup=\(self.wordPopLabel?.stringValue ?? "-")")
        }
    }

    func quitCleanup() {
        terminating = true
        saveSession()
        scrobbleIfNeeded()
    }

    // MARK: UI

    func iconButton(_ name: String, size: CGFloat = 14, action: Selector, tip: String, toggle: Bool = false) -> NSButton {
        let b = NSButton(image: UI.symbol(name, size), target: self, action: action)
        b.isBordered = false
        b.imagePosition = .imageOnly
        b.imageScaling = .scaleNone
        b.toolTip = tip
        b.contentTintColor = .labelColor
        if toggle { b.setButtonType(.toggle) }
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 30).isActive = true
        b.heightAnchor.constraint(equalToConstant: 30).isActive = true
        return b
    }

    /// a toggle icon is accent-coloured while it is on
    func tintToggle(_ b: NSButton) {
        b.contentTintColor = b.state == .on ? .controlAccentColor : .labelColor
    }

    func pillButton(action: Selector) -> NSButton {
        let b = NSButton(title: "", target: self, action: action)
        b.isBordered = false
        b.font = .systemFont(ofSize: 11)
        b.setContentHuggingPriority(.required, for: .horizontal)
        return b
    }

    func setPill(_ b: NSButton, color: NSColor, text: String, tip: String) {
        let s = NSMutableAttributedString(string: "● ", attributes: [
            .font: NSFont.systemFont(ofSize: 9), .foregroundColor: color, .baselineOffset: 1])
        s.append(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor]))
        b.attributedTitle = s
        b.toolTip = tip
        b.isHidden = false
        // a toolbar squeezes a custom view to nothing unless its width is pinned
        let w = ceil(s.size().width) + 10
        if let c = pillWidths[ObjectIdentifier(b)] { c.constant = w }
        else {
            let c = b.widthAnchor.constraint(equalToConstant: w)
            c.isActive = true
            pillWidths[ObjectIdentifier(b)] = c
        }
    }

    func buildUI() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 760),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "FooFlo Desktop"
        window.minSize = NSSize(width: 940, height: 520)
        window.isRestorable = false
        window.center()
        window.setFrameAutosaveName("MainWindow")
        window.toolbarStyle = .unified

        let content = NSView(frame: window.contentView!.bounds)
        content.autoresizingMask = [.width, .height]
        window.contentView = content

        // ---- toolbar: sidebar toggle | search | FM + SSH state | lyrics toggle
        searchItem = NSSearchToolbarItem(itemIdentifier: .fbSearch)
        searchItem.preferredWidthForSearchField = 320
        search = searchItem.searchField
        search.placeholderString = "Пошук: назва, артист, альбом"
        search.delegate = self
        search.target = self
        search.action = #selector(filterChanged)
        search.sendsSearchStringImmediately = true

        func toggleItem(_ id: NSToolbarItem.Identifier, _ symbol: String, _ label: String,
                        _ tip: String, _ action: Selector) -> NSToolbarItem {
            let it = NSToolbarItem(itemIdentifier: id)
            it.image = UI.symbol(symbol, 15)
            it.label = label
            it.toolTip = tip
            it.target = self
            it.action = action
            it.isBordered = true
            return it
        }
        let treeItem = toggleItem(.fbTree, "sidebar.left", "Бібліотека", "Показати / сховати дерево папок (⌘B)",
                                  #selector(toggleTree))
        let lyrItem = toggleItem(.fbLyrics, "quote.bubble", "Лірика", "Показати / сховати тексти пісень (⌘L)",
                                 #selector(toggleLyrics))
        treeItem.isNavigational = true        // sits at the far left, before the title
        treeToolbarItem = treeItem
        lyricsToolbarItem = lyrItem
        sshButton = pillButton(action: #selector(sshReconnect))
        sshButton.isHidden = true
        fmButton = pillButton(action: #selector(fmStatusClicked))
        fmButton.isHidden = true
        let sshItem = NSToolbarItem(itemIdentifier: .fbSsh)
        sshItem.view = sshButton
        sshItem.label = "SSH"
        let fmItem = NSToolbarItem(itemIdentifier: .fbFm)
        fmItem.view = fmButton
        fmItem.label = "Статистика"
        toolbarItems = [.fbTree: treeItem, .fbSearch: searchItem, .fbFm: fmItem, .fbSsh: sshItem, .fbLyrics: lyrItem]
        let tb = NSToolbar(identifier: "MainToolbar")
        tb.delegate = self
        tb.displayMode = .iconOnly
        tb.allowsUserCustomization = false
        tb.centeredItemIdentifiers = [.fbSearch]   // the search belongs to the playlist in the middle
        window.toolbar = tb

        // ---- playlist table
        table = NSTableView()
        table.dataSource = self
        table.delegate = self
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = false
        table.gridStyleMask = []
        table.intercellSpacing = NSSize(width: 12, height: 0)
        table.target = self
        table.doubleAction = #selector(rowDoubleClicked)
        let cols: [(String, String, CGFloat)] = [
            ("love", "♥", 30), ("title", "Назва", 280), ("artist", "Артист", 150),
            ("album", "Альбом", 150), ("dur", "Час", 55), ("plays", "▶", 40),
            ("path", "Шлях", 420),
        ]
        for (id, name, w) in cols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = name; c.width = w
            c.minWidth = id == "love" ? 24 : 36
            if id == "dur" || id == "plays" { c.headerCell.alignment = .right }
            table.addTableColumn(c)
        }
        // column order + widths persist (must be set after the columns exist)
        table.autosaveName = "PlaylistColumns"
        table.autosaveTableColumns = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnResizing = true
        let menu = NSMenu()
        ctxEditItem = menu.addItem(withTitle: "Редагувати теги… (⌘E)",
                                   action: #selector(editTagsFromMenu), keyEquivalent: "")
        ctxQueueItem = menu.addItem(withTitle: "Додати в чергу (⌃Q)",
                                    action: #selector(addToQueue), keyEquivalent: "")
        ctxLoveItem = menu.addItem(withTitle: "Лайкнути / зняти лайк",
                                   action: #selector(loveFromMenu), keyEquivalent: "")
        ctxPropsItem = menu.addItem(withTitle: "Властивості файлу",
                                    action: #selector(showProperties), keyEquivalent: "")
        ctxArtistItem = menu.addItem(withTitle: "Виконавець — інформація",
                                     action: #selector(artistInfoFromMenu), keyEquivalent: "")
        ctxAlbumItem = menu.addItem(withTitle: "Альбом — інформація",
                                    action: #selector(albumInfoFromMenu), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Рескан бібліотеки", action: #selector(rescan), keyEquivalent: "")
        menu.addItem(withTitle: "Перепід'єднати SSH", action: #selector(sshReconnect), keyEquivalent: "")
        menu.addItem(withTitle: "Налаштування…", action: #selector(openSettings), keyEquivalent: "")
        menu.addItem(.separator())
        ctxRenameItem = menu.addItem(withTitle: "Перейменувати файл…",
                                     action: #selector(renameFileFromMenu), keyEquivalent: "")
        ctxDeleteItem = menu.addItem(withTitle: "Видалити файл…",
                                     action: #selector(deleteFileFromMenu), keyEquivalent: "")
        for it in menu.items { it.target = self }
        menu.delegate = self
        table.menu = menu

        // opaque header: on current macOS the stock one is see-through and the
        // rows scrolling under it make the column names unreadable
        let hv = OpaqueHeaderView(frame: table.headerView?.frame ?? NSRect(x: 0, y: 0, width: 100, height: 28))
        table.headerView = hv
        let hdrMenu = NSMenu()
        hdrMenu.delegate = self
        headerMenu = hdrMenu
        table.headerView?.menu = hdrMenu

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        playlistScroll = scroll

        // ---- sidebar: folder filter + tree
        outline = NSOutlineView()
        let tcol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        tcol.title = "Бібліотека"
        outline.addTableColumn(tcol)
        outline.outlineTableColumn = tcol
        outline.dataSource = self
        outline.delegate = self
        outline.headerView = nil
        outline.style = .inset
        outline.rowSizeStyle = .default
        outline.indentationPerLevel = 12
        outline.backgroundColor = .clear
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        let treeMenu = NSMenu()
        treeMenu.addItem(withTitle: "Показати всі треки", action: #selector(clearFolderFilter), keyEquivalent: "")
        treeRescanItem = treeMenu.addItem(withTitle: "Рескан бібліотеки",
                                          action: #selector(rescanTreeFolder), keyEquivalent: "")
        treeRenameItem = treeMenu.addItem(withTitle: "Перейменувати папку…",
                                          action: #selector(renameFolderFromTree), keyEquivalent: "")
        treeDeleteItem = treeMenu.addItem(withTitle: "Видалити папку…",
                                          action: #selector(deleteFolderFromTree), keyEquivalent: "")
        for it in treeMenu.items { it.target = self }
        treeMenu.delegate = self
        self.treeMenu = treeMenu
        outline.menu = treeMenu
        let treeScroll = NSScrollView()
        treeScroll.documentView = outline
        treeScroll.hasVerticalScroller = true
        treeScroll.autohidesScrollers = true
        treeScroll.drawsBackground = false
        treeScroll.borderType = .noBorder
        treeSearch = NSSearchField(frame: .zero)
        treeSearch.placeholderString = "Фільтр папок"
        treeSearch.controlSize = .small
        treeSearch.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        treeSearch.toolTip = "Показати лише папки, що збігаються з введеним"
        treeSearch.target = self
        treeSearch.action = #selector(treeFilterChanged)
        treeSearch.sendsSearchStringImmediately = true
        let side = NSVisualEffectView()
        side.material = .sidebar
        side.blendingMode = .behindWindow
        for v in [treeSearch, treeScroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            side.addSubview(v)
        }
        NSLayoutConstraint.activate([
            treeSearch.topAnchor.constraint(equalTo: side.topAnchor, constant: 10),
            treeSearch.leadingAnchor.constraint(equalTo: side.leadingAnchor, constant: 10),
            treeSearch.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -10),
            treeScroll.topAnchor.constraint(equalTo: treeSearch.bottomAnchor, constant: 6),
            treeScroll.leadingAnchor.constraint(equalTo: side.leadingAnchor),
            treeScroll.trailingAnchor.constraint(equalTo: side.trailingAnchor),
            treeScroll.bottomAnchor.constraint(equalTo: side.bottomAnchor),
        ])
        treePane = side

        // ---- playlist pane: table + queue under it
        let playlistPane = NSStackView(views: [scroll, queue.view])
        playlistPane.orientation = .vertical
        playlistPane.alignment = .leading
        playlistPane.spacing = 4
        scroll.widthAnchor.constraint(equalTo: playlistPane.widthAnchor).isActive = true
        queue.view.widthAnchor.constraint(equalTo: playlistPane.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        scroll.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        scroll.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        // ---- lyrics pane: title | lyrics ⟷ AI panel | status | AI modes
        func textView(size: CGFloat, inset: NSSize) -> (NSTextView, NSScrollView) {
            let tv = NSTextView()
            tv.isEditable = false
            tv.isSelectable = true
            tv.isRichText = true
            tv.drawsBackground = false
            tv.font = .systemFont(ofSize: size)
            tv.textContainerInset = inset
            tv.isVerticallyResizable = true
            tv.isHorizontallyResizable = false
            tv.autoresizingMask = [.width]
            tv.textContainer?.widthTracksTextView = true
            tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            let sv = NSScrollView()
            sv.documentView = tv
            sv.hasVerticalScroller = true
            sv.autohidesScrollers = true
            sv.drawsBackground = false
            sv.borderType = .noBorder
            return (tv, sv)
        }
        let (lt, lscroll) = textView(size: 16, inset: NSSize(width: 14, height: 14))
        lyricsText = lt
        lyricsScroll = lscroll
        let (at, aiScroll) = textView(size: 13, inset: NSSize(width: 12, height: 10))
        aiAnswer = at
        aiAnswerScroll = aiScroll

        lyricsHeader = NSTextField(string: "")
        lyricsHeader.font = .systemFont(ofSize: 15, weight: .semibold)
        lyricsHeader.isBordered = false
        lyricsHeader.drawsBackground = false
        lyricsHeader.focusRingType = .none
        lyricsHeader.lineBreakMode = .byTruncatingTail
        lyricsHeader.usesSingleLineMode = true
        lyricsHeader.placeholderString = "Артист — Трек (Enter = шукати текст)"
        lyricsHeader.toolTip = "Можна виправити й натиснути Enter — текст шукатиметься за цим рядком"
        lyricsHeader.target = self
        lyricsHeader.action = #selector(lyricsQueryEdited)

        aiInput = NSTextField(string: "")
        aiInput.placeholderString = "Питання про пісню… (⏎)"
        aiInput.font = .systemFont(ofSize: 12)
        aiInput.target = self
        aiInput.action = #selector(aiAsk)
        aiInput.setContentHuggingPriority(.defaultLow, for: .horizontal)
        aiGenButton = NSButton(title: "Згенерувати", target: self, action: #selector(aiGenClicked))
        aiGenButton.bezelStyle = .rounded
        aiGenButton.controlSize = .small
        aiGenButton.image = UI.symbol("sparkles", 11)
        aiGenButton.imagePosition = .imageLeading
        aiGenButton.toolTip = "Запустити Claude для цієї пісні (результат збережеться на сервері, не в файлі)"
        aiClearButton = NSButton(title: "Стерти", target: self, action: #selector(aiClearChat))
        aiClearButton.bezelStyle = .rounded
        aiClearButton.controlSize = .small
        aiClearButton.toolTip = "Стерти історію питань до цієї пісні (і з сервера)"
        aiLayoutButton = iconButton("rectangle.split.2x1", size: 13, action: #selector(aiLayoutClicked), tip: "")
        let aiActionRow = NSStackView(views: [aiInput, aiGenButton, aiClearButton, NSView(), aiLayoutButton])
        aiActionRow.spacing = 6
        aiActionRow.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 6)
        aiActionRow.setClippingResistancePriority(.defaultLow, for: .horizontal)
        for v in [aiInput, aiGenButton, aiClearButton] as [NSView] {
            v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let aiBox = NSStackView(views: [aiScroll, aiActionRow])
        aiBox.orientation = .vertical
        aiBox.alignment = .leading
        aiBox.spacing = 2
        aiScroll.widthAnchor.constraint(equalTo: aiBox.widthAnchor).isActive = true
        aiActionRow.widthAnchor.constraint(equalTo: aiBox.widthAnchor).isActive = true
        aiActionRow.setHuggingPriority(.required, for: .vertical)
        aiBox.isHidden = true
        self.aiBox = aiBox
        func soft(_ c: NSLayoutConstraint) -> NSLayoutConstraint { c.priority = NSLayoutConstraint.Priority(999); return c }
        aiBoxMinHeight = soft(aiBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 110))
        aiBoxMinWidth = soft(aiBox.widthAnchor.constraint(greaterThanOrEqualToConstant: 170))
        aiLyricsMinWidth = soft(lscroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 170))
        soft(lscroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 110)).isActive = true
        lyricsText.delegate = self
        aiAnswer.delegate = self

        aiSplit = NSSplitView()
        aiSplit.isVertical = false
        aiSplit.dividerStyle = .thin
        aiSplit.addArrangedSubview(lscroll)
        aiSplit.addArrangedSubview(aiBox)
        // the lyrics absorb resizes, the AI panel keeps its size; holding must
        // beat the panes' hugging or layout snaps the divider back
        for v in [lscroll, aiBox, aiScroll] as [NSView] {
            v.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
            v.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        }
        aiSplit.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 0)
        aiSplit.setHoldingPriority(NSLayoutConstraint.Priority(270), forSubviewAt: 1)
        aiSplit.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        aiSplit.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        aiStatus = NSTextField(labelWithString: "")
        aiStatus.font = .systemFont(ofSize: 11)
        aiStatus.textColor = .secondaryLabelColor
        aiStatus.lineBreakMode = .byTruncatingTail
        aiStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        aiSeg = NSSegmentedControl(labels: ["Тлумачення", "Переклад", "Питання"], trackingMode: .selectAny,
                                   target: self, action: #selector(aiSegClicked))
        for (i, sym) in ["lightbulb", "globe", "bubble.left"].enumerated() {
            aiSeg.setImage(UI.symbol(sym, 11), forSegment: i)
            aiSeg.setImageScaling(.scaleNone, forSegment: i)
        }
        aiSeg.setToolTip("Тлумачення пісні (songmeanings + веб). Ще раз — сховати", forSegment: 0)
        aiSeg.setToolTip("Переклад українською + переклад кожного слова (клікни слово в тексті). Ще раз — сховати", forSegment: 1)
        aiSeg.setToolTip("Питання про пісню, історія зберігається. Ще раз — сховати", forSegment: 2)
        aiSeg.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let lp = NSView()
        for v in [lyricsHeader, aiSplit, aiStatus, aiSeg] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            lp.addSubview(v)
        }
        NSLayoutConstraint.activate([
            lyricsHeader.topAnchor.constraint(equalTo: lp.topAnchor, constant: 12),
            lyricsHeader.leadingAnchor.constraint(equalTo: lp.leadingAnchor, constant: 16),
            lyricsHeader.trailingAnchor.constraint(equalTo: lp.trailingAnchor, constant: -16),
            aiSplit.topAnchor.constraint(equalTo: lyricsHeader.bottomAnchor, constant: 6),
            aiSplit.leadingAnchor.constraint(equalTo: lp.leadingAnchor),
            aiSplit.trailingAnchor.constraint(equalTo: lp.trailingAnchor),
            aiStatus.topAnchor.constraint(equalTo: aiSplit.bottomAnchor, constant: 6),
            aiStatus.leadingAnchor.constraint(equalTo: lp.leadingAnchor, constant: 16),
            aiStatus.trailingAnchor.constraint(equalTo: lp.trailingAnchor, constant: -16),
            aiStatus.heightAnchor.constraint(equalToConstant: 14),
            aiSeg.topAnchor.constraint(equalTo: aiStatus.bottomAnchor, constant: 6),
            aiSeg.leadingAnchor.constraint(equalTo: lp.leadingAnchor, constant: 14),
            aiSeg.trailingAnchor.constraint(lessThanOrEqualTo: lp.trailingAnchor, constant: -14),
            aiSeg.bottomAnchor.constraint(equalTo: lp.bottomAnchor, constant: -12),
        ])
        lyricsPane = lp

        // ---- main split. The tree and the lyrics keep their widths, the
        // playlist (lowest holding priority) absorbs window resizes.
        lyricsSplit = NSSplitView()
        lyricsSplit.isVertical = true
        lyricsSplit.dividerStyle = .thin
        lyricsSplit.translatesAutoresizingMaskIntoConstraints = false
        lyricsSplit.addArrangedSubview(side)
        lyricsSplit.addArrangedSubview(playlistPane)
        lyricsSplit.addArrangedSubview(lp)
        lyricsSplit.setHoldingPriority(NSLayoutConstraint.Priority(290), forSubviewAt: 0)
        lyricsSplit.setHoldingPriority(NSLayoutConstraint.Priority(250), forSubviewAt: 1)
        lyricsSplit.setHoldingPriority(NSLayoutConstraint.Priority(280), forSubviewAt: 2)
        let minTree = soft(side.widthAnchor.constraint(greaterThanOrEqualToConstant: 150))
        let minList = soft(playlistPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 300))
        let minLyr = soft(lp.widthAnchor.constraint(greaterThanOrEqualToConstant: 300))
        minTree.isActive = true
        minList.isActive = true
        minLyr.isActive = true
        treeMinWidth = minTree
        lyricsMinWidth = minLyr
        content.addSubview(lyricsSplit)
        // divider positions are remembered only when the USER drags them
        NotificationCenter.default.addObserver(self, selector: #selector(mainSplitResized(_:)),
            name: NSSplitView.didResizeSubviewsNotification, object: lyricsSplit)
        NotificationCenter.default.addObserver(self, selector: #selector(aiSplitResized(_:)),
            name: NSSplitView.didResizeSubviewsNotification, object: aiSplit)
        // manual scrolling in the lyrics / translation pauses the auto-follow for a while
        for sv in [lscroll, aiScroll] {
            NotificationCenter.default.addObserver(self, selector: #selector(lyricsUserScrolled(_:)),
                name: NSScrollView.willStartLiveScrollNotification, object: sv)
            NotificationCenter.default.addObserver(self, selector: #selector(lyricsUserScrolled(_:)),
                name: NSScrollView.didEndLiveScrollNotification, object: sv)
        }

        // ---- player bar
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        artView = NSImageView()
        artView.imageScaling = .scaleProportionallyUpOrDown
        artView.wantsLayer = true
        artView.layer?.cornerRadius = 6
        artView.layer?.masksToBounds = true
        artView.layer?.backgroundColor = NSColor.gray.withAlphaComponent(0.16).cgColor
        artView.image = UI.symbol("music.note", 18, .regular)
        artView.contentTintColor = .tertiaryLabelColor
        artView.translatesAutoresizingMaskIntoConstraints = false
        artView.widthAnchor.constraint(equalToConstant: 42).isActive = true
        artView.heightAnchor.constraint(equalToConstant: 42).isActive = true
        // the cover / artist photo opens the artist card, same as the artist link
        artView.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(nowArtistClicked)))
        artView.toolTip = "Інформація про виконавця"

        nowLabel = NSButton(title: "Нічого не грає", target: self, action: #selector(revealNowPlaying))
        nowLabel.isBordered = false
        nowLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nowLabel.alignment = .left
        nowLabel.contentTintColor = .labelColor
        nowLabel.cell?.lineBreakMode = .byTruncatingTail
        nowLabel.toolTip = "Клік — знайти цей трек у плейлисті"
        nowLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(100), for: .horizontal)
        nowLabel.setContentHuggingPriority(NSLayoutConstraint.Priority(100), for: .horizontal)
        nowSub = NSTextField(labelWithString: "")
        nowSub.font = .systemFont(ofSize: 11)
        nowSub.textColor = .secondaryLabelColor
        nowSub.lineBreakMode = .byTruncatingTail
        nowSub.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(100), for: .horizontal)
        nowSub.setContentHuggingPriority(NSLayoutConstraint.Priority(100), for: .horizontal)
        // "Artist — Album  ·  N прослух.": artist and album are links to the FM info popup
        nowArtistLink = LinkButton()
        nowArtistLink.target = self
        nowArtistLink.action = #selector(nowArtistClicked)
        nowArtistLink.toolTip = "Інформація про виконавця"
        nowAlbumLink = LinkButton()
        nowAlbumLink.target = self
        nowAlbumLink.action = #selector(nowAlbumClicked)
        nowAlbumLink.toolTip = "Інформація про альбом"
        nowDash = NSTextField(labelWithString: " — ")
        nowDash.font = .systemFont(ofSize: 11)
        nowDash.textColor = .secondaryLabelColor
        nowDash.setContentHuggingPriority(NSLayoutConstraint.Priority(900), for: .horizontal)
        nowDash.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(900), for: .horizontal)
        for l in [nowArtistLink!, nowAlbumLink!] {
            l.setContentHuggingPriority(NSLayoutConstraint.Priority(800), for: .horizontal)
        }
        let subRow = NSStackView(views: [nowArtistLink, nowDash, nowAlbumLink, nowSub])
        subRow.orientation = .horizontal
        subRow.spacing = 0
        subRow.alignment = .firstBaseline
        nowSubRow = subRow
        let info = NSStackView(views: [nowLabel, subRow])
        info.orientation = .vertical
        info.alignment = .leading
        info.spacing = 1
        let infoW = info.widthAnchor.constraint(equalToConstant: 250)
        infoW.priority = NSLayoutConstraint.Priority(600)
        infoW.isActive = true
        info.widthAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true
        nowLabel.widthAnchor.constraint(equalTo: info.widthAnchor).isActive = true
        subRow.widthAnchor.constraint(equalTo: info.widthAnchor).isActive = true

        let prev = iconButton("backward.fill", size: 14, action: #selector(prevTrack), tip: "Попередній трек (⌃↑)")
        playButton = iconButton("play.fill", size: 20, action: #selector(togglePlay), tip: "Грати / пауза (пробіл)")
        playButton.widthAnchor.constraint(equalToConstant: 36).isActive = true
        let next = iconButton("forward.fill", size: 14, action: #selector(nextTrack), tip: "Наступний трек (⌃↓)")
        let transport = NSStackView(views: [prev, playButton, next])
        transport.spacing = 0

        seekSlider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: self, action: #selector(seeked))
        seekSlider.isContinuous = true
        seekSlider.controlSize = .small
        seekSlider.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        seekSlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        timeLabel = NSTextField(labelWithString: "0:00 / 0:00")
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        timeLabel.textColor = .secondaryLabelColor
        timeLabel.alignment = .right
        timeLabel.widthAnchor.constraint(equalToConstant: 88).isActive = true

        loveButton = iconButton("heart", size: 15, action: #selector(toggleLove), tip: "Лайк")
        randomButton = iconButton("dice", size: 15, action: #selector(jumpToRandom),
                                  tip: "Перейти до випадкового треку з поточного списку")
        stopOnceButton = iconButton("stop.circle", size: 16, action: #selector(stopOnceToggled),
                                    tip: "Стоп після поточного треку (⌃S); вимкнеться сама після завершення", toggle: true)
        stopAlwaysButton = iconButton("pin", size: 14, action: #selector(stopAlwaysToggled),
                                      tip: "Зафіксувати: стоп після кожного треку", toggle: true)
        shuffleButton = iconButton("shuffle", size: 14, action: #selector(shuffleToggled),
                                   tip: "Грати у випадковому порядку", toggle: true)
        let volIcon = NSImageView(image: UI.symbol("speaker.wave.2.fill", 12))
        volIcon.contentTintColor = .secondaryLabelColor
        volSlider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: self, action: #selector(volChanged))
        volSlider.isContinuous = true
        volSlider.controlSize = .small
        volSlider.widthAnchor.constraint(equalToConstant: 84).isActive = true

        outputButton = iconButton("laptopcomputer", size: 15, action: #selector(outputClicked),
                                  tip: "Де грає: цей Mac")
        let row = NSStackView(views: [artView, info, transport, seekSlider, timeLabel, loveButton, randomButton,
                                      shuffleButton, stopOnceButton, stopAlwaysButton, outputButton, volIcon, volSlider])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.setCustomSpacing(10, after: artView)
        row.setCustomSpacing(14, after: info)
        row.setCustomSpacing(10, after: transport)
        row.setCustomSpacing(12, after: timeLabel)
        row.setCustomSpacing(2, after: loveButton)
        row.setCustomSpacing(2, after: randomButton)
        row.setCustomSpacing(2, after: shuffleButton)
        row.setCustomSpacing(2, after: stopOnceButton)
        row.setCustomSpacing(12, after: stopAlwaysButton)
        row.setCustomSpacing(6, after: outputButton)
        row.setCustomSpacing(4, after: volIcon)
        row.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(sep)
        bar.addSubview(row)
        content.addSubview(bar)

        NSLayoutConstraint.activate([
            lyricsSplit.topAnchor.constraint(equalTo: content.topAnchor),
            lyricsSplit.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            lyricsSplit.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            lyricsSplit.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: 60),
            sep.topAnchor.constraint(equalTo: bar.topAnchor),
            sep.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            row.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -16),
            row.centerYAnchor.constraint(equalTo: bar.centerYAnchor, constant: 1),
        ])

        window.initialFirstResponder = table
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(table)
        NSApp.activate(ignoringOtherApps: true)

        // single click on a lyric word → popup with its translation. The word is
        // resolved right at mouse-down (the pane may scroll before mouse-up).
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] ev in
            guard let self, ev.window == self.window, ev.clickCount == 1,
                  ev.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty,
                  self.lyricsVisible, self.lyricsText.window != nil,
                  self.lyricsText.visibleRect.contains(self.lyricsText.convert(ev.locationInWindow, from: nil)),
                  let range = self.lyricWordRange(atWindowPoint: ev.locationInWindow)
            else { return ev }
            self.afterMouseUp { self.lyricsWordClicked(range: range) }
            return ev
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard let self, ev.window == self.window else { return ev }
            // window-wide shortcuts: these win over focused text fields
            let ctrl = ev.modifierFlags.contains(.control)
            switch ev.keyCode {
            case 53: // Escape: clear the search if it holds text, else minimize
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
            case 120:    // F2 = tag editor even when the search field has focus
                self.editTagsSelected(); return nil
            default: break
            }
            // typing in any text field: let keys through
            if self.window.firstResponder is NSText { return ev }
            if self.queue.handlesKey(ev) { return nil }
            if ev.keyCode == 36, let fi = self.filteredIndex(forRow: self.table.selectedRow) {
                self.playRow(fi); return nil
            }
            if ev.keyCode == 49 { self.togglePlay(); return nil }
            return ev
        }
    }

    // MARK: panes / dividers

    func updateToggleItems() {
        lyricsMenuItem?.state = lyricsVisible ? .on : .off
        treeMenuItem?.state = treeVisible ? .on : .off
        lyricsToolbarItem?.image = UI.symbol(lyricsVisible ? "quote.bubble.fill" : "quote.bubble", 15)
        treeToolbarItem?.image = UI.symbol("sidebar.left", 15, treeVisible ? .semibold : .regular)
    }

    func setLyricsVisible(_ visible: Bool) {
        lyricsVisible = visible
        Config.shared.lyricsEnabled = visible
        lyricsMinWidth?.isActive = visible   // a hidden pane must be allowed to be 0 wide
        lyricsPane?.isHidden = !visible
        updateToggleItems()
        applyMainSplit()
        guard visible else { wordPopover?.close(); return }
        if let t = nowPlaying, currentLyrics == nil { startLyrics(for: t) }
        lastLyricsIdx = -2                    // re-highlight the current line on the next tick
        if aiMode != nil { placeAISplit() }
    }

    @objc func toggleTree() {
        treeVisible.toggle()
        Config.shared.treeVisible = treeVisible
        treeMinWidth?.isActive = treeVisible
        treePane.isHidden = !treeVisible
        updateToggleItems()
        applyMainSplit()
    }

    /// put both main dividers where the saved pane widths say
    func applyMainSplit() {
        guard let split = lyricsSplit, split.window != nil else { return }
        treeMinWidth?.isActive = treeVisible
        split.adjustSubviews()
        split.layoutSubtreeIfNeeded()   // the split must see isHidden changes before setPosition
        let W = split.bounds.width, t = split.dividerThickness
        guard W > 400 else { return }
        layoutApplying = true
        defer { layoutApplying = false }
        let c = Config.shared
        let tw = treeVisible ? min(max(CGFloat(c.treeWidth), 150), W * 0.4) : 0
        // divider 1 first: moving it redistributes the left panes, then pin divider 0
        if lyricsVisible {
            let lw = min(max(CGFloat(c.lyricsWidth), 300), W - 300 - tw - 2 * t)
            split.setPosition(W - lw - t, ofDividerAt: 1)
        }
        if treeVisible { split.setPosition(tw, ofDividerAt: 0) }
        if lyricsVisible, aiMode != nil { placeAISplit() }
    }

    @objc func mainSplitResized(_ n: Notification) {
        // only a divider drag carries the divider index — window resizes and
        // layout passes never overwrite the saved widths
        guard n.userInfo?["NSSplitViewDividerIndex"] != nil, !layoutApplying, isReady,
              NSEvent.pressedMouseButtons & 1 != 0 else { return }
        if treeVisible, treePane.frame.width >= 140 { Config.shared.treeWidth = Double(treePane.frame.width) }
        if lyricsVisible, let lp = lyricsPane, lp.frame.width >= 280 { Config.shared.lyricsWidth = Double(lp.frame.width) }
    }

    func placeAISplit(attempt: Int = 0) {
        DispatchQueue.main.async { [self] in
            guard aiMode != nil, lyricsVisible else { return }
            let side = aiSplit.isVertical
            let H = side ? aiSplit.bounds.width : aiSplit.bounds.height
            // before the first real layout the split is tiny — try again shortly
            guard H > 240 else {
                if attempt < 20 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.placeAISplit(attempt: attempt + 1) }
                }
                return
            }
            let t = aiSplit.dividerThickness
            let saved = CGFloat(side ? Config.shared.aiPanelWidth : Config.shared.aiPanelHeight)
            let minP: CGFloat = side ? 170 : 110
            // a sane share: neither half can be restored squeezed shut
            let h = min(max(saved > 0 ? saved : (H - t) / 2, minP), (H - t) * 0.72)
            layoutApplying = true
            aiSplit.setPosition(H - h - t, ofDividerAt: 0)
            layoutApplying = false
        }
    }

    @objc func aiSplitResized(_ n: Notification) {
        guard n.userInfo?["NSSplitViewDividerIndex"] != nil, !layoutApplying,
              NSEvent.pressedMouseButtons & 1 != 0, aiMode != nil, !aiBox.isHidden, lyricsVisible else { return }
        if aiSplit.isVertical {
            guard aiSplit.bounds.width > 240, aiBox.frame.width >= 160 else { return }
            Config.shared.aiPanelWidth = Double(aiBox.frame.width)
        } else {
            guard aiSplit.bounds.height > 240, aiBox.frame.height >= 100 else { return }
            Config.shared.aiPanelHeight = Double(aiBox.frame.height)
        }
    }

    // MARK: connection state (toolbar pills)

    var sshHosts: Set<String> { Set(Config.shared.libraryDirs.compactMap { parseSftp($0)?.host }) }

    func watchSshHosts() {
        SshMonitor.shared.watch(sshHosts)
        updateSshStatus()
    }

    func updateSshStatus() {
        let hosts = sshHosts
        guard !hosts.isEmpty else { sshButton.isHidden = true; return }
        let st = SshMonitor.shared.states
        let names = hosts.sorted().joined(separator: ", ")
        var down: (host: String, attempt: Int)?
        for h in hosts.sorted() { if case .reconnecting(let n)? = st[h] { down = (h, n); break } }
        if let d = down {
            let err = SshMonitor.shared.errors[d.host] ?? ""
            setPill(sshButton, color: .systemRed, text: "\(d.host): немає зв'язку · спроба \(d.attempt)",
                    tip: "SSH до «\(d.host)» не відповідає: \(err)\nПробую знову автоматично. Клік — спробувати зараз.")
        } else if let h = hosts.sorted().first(where: { st[$0] != .online }) {
            setPill(sshButton, color: .systemYellow, text: "\(h): під'єднання…",
                    tip: "Перевіряю SSH-з'єднання з «\(h)»…")
        } else {
            setPill(sshButton, color: .systemGreen, text: names,
                    tip: "SSH: на зв'язку з «\(names)». Перевіряється кожні 20 с. Клік — перевірити зараз і пересканувати.")
        }
    }

    @objc func sshReconnect() {
        SshMonitor.shared.checkNow()
        lib.scan()
    }

    /// the link was down and is back: refresh the library, resume a failed stream
    func sshCameBack() {
        lib.scan()
        Task { await SettingsSync.shared.syncIfDue(minInterval: 10) }
        // a dead stream is reopened; a speaker is never started by itself
        if player.isLocal, let pos = playbackFailedAt, let t = nowPlaying { startTrack(t, at: pos, autoplay: true) }
    }

    func updateFmStatus() {
        let fm = FmServer.shared
        guard fm.isEnabled else { fmButton.isHidden = true; return }
        let pending = fm.pendingCount
        let q = pending > 0 ? " · черга: \(pending)" : ""
        switch fm.status {
        case .authFailed:
            setPill(fmButton, color: .systemRed, text: "FM: токен не прийнято" + q,
                    tip: "Сервер статистики відхилив токен (401). Клік — відкрити налаштування.")
        case .unreachable:
            setPill(fmButton, color: .systemOrange, text: "FM: сервер недоступний" + q,
                    tip: "Скроблінг і лайки чекають у черзі й підуть, коли сервер відповість (повтор кожні 5 хв).")
        case .ok:
            setPill(fmButton, color: pending > 0 ? .systemYellow : .systemGreen, text: "FM" + q,
                    tip: pending > 0 ? "Є \(pending) подій у черзі на відправку."
                                     : "Сервер статистики на зв'язку: скроблінг, лайки й плейкаунти синхронізовано.")
        case .idle:
            setPill(fmButton, color: .systemGray, text: "FM" + q, tip: "Сервер статистики: ще не було запитів.")
        }
    }

    @objc func fmStatusClicked() { SettingsWindow.shared.show(tab: 3) }

    // MARK: session (saved continuously, restored once the library is there)

    func expandedTreePaths() -> [String] {
        var out: [String] = []
        func walk(_ n: FolderNode) {
            if outline.isItemExpanded(n) { out.append(n.path) }
            for c in n.children { walk(c) }
        }
        for r in treeRoots { walk(r) }
        return out
    }

    func saveSession() {
        guard sessionReady else { return }
        let c = Config.shared
        c.volume = player.macVolume   // the Mac's own volume, never a speaker's
        c.searchText = search.stringValue
        c.folderFilterPath = folderFilter ?? ""
        c.treeFilterText = treeSearch.stringValue
        c.playlistScrollY = Double(playlistScroll?.contentView.bounds.origin.y ?? 0)
        if let t = track(forRow: table.selectedRow) { c.selectedTrackKey = trackKey(t) }
        if treeQuery.isEmpty { c.treeExpanded = expandedTreePaths() }   // a filtered tree shows clones
        if player.hasItem, playbackFailedAt == nil { c.lastTrackPos = player.position }
    }

    /// expanded folders + the selected folder, after any tree rebuild
    func restoreTreeState(expanded: [String]) {
        treeRestoring = true
        defer { treeRestoring = false }
        if !treeQuery.isEmpty || !treeSearch.stringValue.isEmpty {
            treeFilterChanged()
        } else {
            for p in expanded.sorted(by: { $0.count < $1.count }) {
                for n in treeChain(to: p) { outline.expandItem(n) }
            }
        }
        guard let ff = folderFilter else { return }
        // the displayed nodes (clones while a tree filter is on)
        var found: FolderNode?
        func walk(_ n: FolderNode) -> Bool {
            if n.path == ff { found = n; return true }
            for ch in n.children where walk(ch) { outline.expandItem(n); return true }
            return false
        }
        for r in displayRoots where walk(r) { break }
        if let n = found {
            let row = outline.row(forItem: n)
            if row >= 0 {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                if !sessionReady { outline.scrollRowToVisible(row) }
            }
        }
    }

    func restoreSession() {
        // wait for real data: a scan start fires onUpdated with an empty list
        guard !sessionRestored, !lib.tracks.isEmpty else { return }
        sessionRestored = true
        pushAINotes()
        restoreQueue()
        let c = Config.shared
        if !c.folderFilterPath.isEmpty { folderFilter = c.folderFilterPath }
        if !c.treeFilterText.isEmpty { treeSearch.stringValue = c.treeFilterText }
        applyFilter()
        restoreTreeState(expanded: c.treeExpanded)

        // the selected row (may differ from the playing one) and the scroll position
        let selKey = c.selectedTrackKey.isEmpty ? c.lastTrackKey : c.selectedTrackKey
        var selRow = -1
        if !selKey.isEmpty, let fi = filtered.firstIndex(where: { trackKey($0) == selKey }),
           let r = row(forFilteredIndex: fi) {
            selRow = r
            table.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
        }
        let savedY = c.playlistScrollY

        // the track that was in the player: same position, playing or paused as it was
        let key = c.lastTrackKey
        if !key.isEmpty, let t = lib.tracks.first(where: { trackKey($0) == key }) {
            // never start sound on a speaker just because the app started
            let resume = c.wasPlaying && player.isLocal
            var pos = c.lastTrackPos
            if t.duration > 0, pos > t.duration - 3 { pos = 0 }
            startTrack(t, at: pos, autoplay: resume)
        }
        player.beginAdopt()   // a speaker that already plays our track is taken over as it is
        DispatchQueue.main.async {
            if savedY > 0 {
                self.playlistScroll.contentView.scroll(to: NSPoint(x: 0, y: savedY))
                self.playlistScroll.reflectScrolledClipView(self.playlistScroll.contentView)
            } else if selRow >= 0 {
                self.table.scrollRowToVisible(selRow)
            }
            self.sessionReady = true
        }
    }
}
