// Settings window — Бібліотека / Лірика / AI / Статистика.

import AppKit

@MainActor
final class SettingsWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    static let shared = SettingsWindow()

    private var window: NSWindow?
    private var dirsTable: NSTableView!
    private var geniusField: NSTextField!
    private var aiPathField: NSTextField!
    private var aiModelField: NSTextField!
    private var lyricsCheck: NSButton!
    private var lastfmCheck: NSButton!
    private var groupsCheck: NSButton!
    private var serverField: NSTextField!
    private var tokenField: NSSecureTextField!
    private var statusLabel: NSTextField!

    func show(tab: Int = 0) {
        if window == nil { build() }
        (window!.contentView as? NSTabView)?.selectTabViewItem(at: tab)
        reloadDirs()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 380),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Налаштування"
        w.center()

        let tabs = NSTabView(frame: .zero)
        tabs.translatesAutoresizingMaskIntoConstraints = false
        w.contentView = tabs

        // --- Бібліотека tab
        let libTab = NSTabViewItem(identifier: "lib")
        libTab.label = "Бібліотека"
        let libView = NSView()
        dirsTable = NSTableView()
        dirsTable.dataSource = self
        dirsTable.delegate = self
        dirsTable.headerView = nil
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("dir"))
        col.width = 420
        dirsTable.addTableColumn(col)
        let scroll = NSScrollView()
        scroll.documentView = dirsTable
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let addBtn = NSButton(title: "Додати…", target: self, action: #selector(addDir))
        addBtn.bezelStyle = .rounded
        let delBtn = NSButton(title: "Прибрати", target: self, action: #selector(removeDir))
        delBtn.bezelStyle = .rounded
        let rescanBtn = NSButton(title: "Рескан", target: self, action: #selector(rescan))
        rescanBtn.bezelStyle = .rounded
        let phoneBtn = NSButton(title: "Підключити телефон…", target: self, action: #selector(connectPhone))
        phoneBtn.bezelStyle = .rounded
        let hint = NSTextField(wrappingLabelWithString:
            "Локальні теки та sftp:// адреси (напр. sftp://server/home/server/hdd/media/Music).")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        let btnRow = NSStackView(views: [addBtn, delBtn, rescanBtn, NSView(), phoneBtn])
        btnRow.orientation = .horizontal
        btnRow.translatesAutoresizingMaskIntoConstraints = false
        groupsCheck = NSButton(checkboxWithTitle: "Показувати групи за папками в плейлисті",
                               target: self, action: #selector(saveGroups))
        groupsCheck.state = Config.shared.showGroups ? .on : .off
        libView.addSubview(hint)
        libView.addSubview(groupsCheck)
        libView.addSubview(scroll)
        libView.addSubview(btnRow)
        hint.translatesAutoresizingMaskIntoConstraints = false
        groupsCheck.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hint.topAnchor.constraint(equalTo: libView.topAnchor, constant: 12),
            hint.leadingAnchor.constraint(equalTo: libView.leadingAnchor, constant: 14),
            hint.trailingAnchor.constraint(equalTo: libView.trailingAnchor, constant: -14),
            groupsCheck.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 10),
            groupsCheck.leadingAnchor.constraint(equalTo: libView.leadingAnchor, constant: 14),
            scroll.topAnchor.constraint(equalTo: groupsCheck.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: libView.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: libView.trailingAnchor, constant: -14),
            scroll.bottomAnchor.constraint(equalTo: btnRow.topAnchor, constant: -8),
            btnRow.leadingAnchor.constraint(equalTo: libView.leadingAnchor, constant: 14),
            btnRow.bottomAnchor.constraint(equalTo: libView.bottomAnchor, constant: -14),
        ])
        libTab.view = libView
        tabs.addTabViewItem(libTab)

        // --- Лірика tab
        let lyrTab = NSTabViewItem(identifier: "lyr")
        lyrTab.label = "Лірика"
        let lyrView = NSView()
        lyricsCheck = NSButton(checkboxWithTitle: "Показувати панель текстів (📜 або Cmd+L)",
                               target: nil, action: nil)
        lyricsCheck.state = Config.shared.lyricsEnabled ? .on : .off
        let gLabel = NSTextField(labelWithString: "Genius API token (фолбек, якщо LRCLIB мовчить):")
        gLabel.font = .systemFont(ofSize: 11)
        geniusField = NSTextField(string: Config.shared.geniusToken)
        geniusField.placeholderString = "згенерувати на api.genius.com"
        let lyrSave = NSButton(title: "Зберегти", target: self, action: #selector(saveLyrics))
        lyrSave.bezelStyle = .rounded
        let lyrStack = NSStackView(views: [lyricsCheck, gLabel, geniusField, lyrSave])
        lyrStack.orientation = .vertical
        lyrStack.alignment = .leading
        lyrStack.translatesAutoresizingMaskIntoConstraints = false
        lyrView.addSubview(lyrStack)
        NSLayoutConstraint.activate([
            lyrStack.topAnchor.constraint(equalTo: lyrView.topAnchor, constant: 16),
            lyrStack.leadingAnchor.constraint(equalTo: lyrView.leadingAnchor, constant: 16),
            lyrStack.trailingAnchor.constraint(equalTo: lyrView.trailingAnchor, constant: -16),
            geniusField.widthAnchor.constraint(equalTo: lyrStack.widthAnchor),
        ])
        lyrTab.view = lyrView
        tabs.addTabViewItem(lyrTab)

        // --- AI tab (Claude: questions about lyrics, AI lyrics search)
        let aiTab = NSTabViewItem(identifier: "ai")
        aiTab.label = "AI"
        let aiView = NSView()
        let kLabel = NSTextField(labelWithString: "Команда claude (Claude Code), порожньо = знайти автоматично:")
        kLabel.font = .systemFont(ofSize: 11)
        aiPathField = NSTextField(string: Config.shared.aiClaudePath)
        aiPathField.placeholderString = LyricsAI.cliPath() ?? "не знайдено — вкажи шлях"
        let mLabel = NSTextField(labelWithString: "Модель (порожньо = sonnet):")
        mLabel.font = .systemFont(ofSize: 11)
        aiModelField = NSTextField(string: Config.shared.aiModel)
        aiModelField.placeholderString = "sonnet (за замовчуванням) / opus / haiku"
        let aiHint = NSTextField(wrappingLabelWithString:
            "AI працює через твій встановлений Claude Code — ключі не потрібні. Під текстом пісні: "
            + "💡 Тлумачення (songmeanings.com + веб), 🌐 Переклад і 💬 Питання. Усе зберігається "
            + "в базі й у тегах файлу (INTERPRETATION / TRANSLATION / AI_CHAT), Claude вдруге не запускається.")
        aiHint.font = .systemFont(ofSize: 11)
        aiHint.textColor = .secondaryLabelColor
        let aiSave = NSButton(title: "Зберегти", target: self, action: #selector(saveAI))
        aiSave.bezelStyle = .rounded
        let aiStack = NSStackView(views: [kLabel, aiPathField, mLabel, aiModelField, aiHint, aiSave])
        aiStack.orientation = .vertical
        aiStack.alignment = .leading
        aiStack.translatesAutoresizingMaskIntoConstraints = false
        aiView.addSubview(aiStack)
        NSLayoutConstraint.activate([
            aiStack.topAnchor.constraint(equalTo: aiView.topAnchor, constant: 16),
            aiStack.leadingAnchor.constraint(equalTo: aiView.leadingAnchor, constant: 16),
            aiStack.trailingAnchor.constraint(equalTo: aiView.trailingAnchor, constant: -16),
            aiPathField.widthAnchor.constraint(equalTo: aiStack.widthAnchor),
            aiModelField.widthAnchor.constraint(equalTo: aiStack.widthAnchor),
            aiHint.widthAnchor.constraint(equalTo: aiStack.widthAnchor),
        ])
        aiTab.view = aiView
        tabs.addTabViewItem(aiTab)

        // --- Статистика tab (own FM server)
        let fmTab = NSTabViewItem(identifier: "fm")
        fmTab.label = "Статистика"
        let fmView = NSView()
        lastfmCheck = NSButton(checkboxWithTitle: "Скроблінг, лайки, кількість прослуховувань",
                               target: nil, action: nil)
        lastfmCheck.state = Config.shared.fmEnabled ? .on : .off
        serverField = NSTextField(string: Config.shared.fmServer)
        serverField.placeholderString = FmServer.defaultBase
        tokenField = NSSecureTextField(string: Config.shared.fmToken)
        tokenField.placeholderString = "токен доступу"
        statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.lineBreakMode = .byTruncatingTail
        let testBtn = NSButton(title: "Перевірити", target: self, action: #selector(testServer))
        testBtn.bezelStyle = .rounded
        let fmSave = NSButton(title: "Зберегти", target: self, action: #selector(saveFm))
        fmSave.bezelStyle = .rounded
        let openBtn = NSButton(title: "Відкрити сайт", target: self, action: #selector(openFmSite))
        openBtn.bezelStyle = .rounded
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Сервер:"), serverField],
            [NSTextField(labelWithString: "Токен:"), tokenField],
            [NSView(), NSStackView(views: [testBtn, fmSave, openBtn])],
            [NSView(), statusLabel],
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.column(at: 1).xPlacement = .fill
        serverField.widthAnchor.constraint(greaterThanOrEqualToConstant: 330).isActive = true
        tokenField.widthAnchor.constraint(equalTo: serverField.widthAnchor).isActive = true
        fmView.addSubview(lastfmCheck)
        fmView.addSubview(grid)
        lastfmCheck.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            lastfmCheck.topAnchor.constraint(equalTo: fmView.topAnchor, constant: 16),
            lastfmCheck.leadingAnchor.constraint(equalTo: fmView.leadingAnchor, constant: 16),
            grid.topAnchor.constraint(equalTo: lastfmCheck.bottomAnchor, constant: 14),
            grid.leadingAnchor.constraint(equalTo: fmView.leadingAnchor, constant: 16),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: fmView.trailingAnchor, constant: -16),
        ])
        fmTab.view = fmView
        tabs.addTabViewItem(fmTab)

        window = w
    }

    private func reloadDirs() {
        dirsTable?.reloadData()
    }

    // MARK: actions

    @objc private func addDir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.begin { resp in
            guard resp == .OK, let url = panel.url else { return }
            var dirs = Config.shared.libraryDirs
            let p = url.path
            if !dirs.contains(p) { dirs.append(p); Config.shared.libraryDirs = dirs }
            Task { @MainActor in
                self.reloadDirs()
                AppDelegate.shared?.lib.scan()
            }
        }
    }

    @objc private func removeDir() {
        let row = dirsTable.selectedRow
        guard row >= 0 else { return }
        var dirs = Config.shared.libraryDirs
        guard row < dirs.count else { return }
        dirs.remove(at: row)
        Config.shared.libraryDirs = dirs
        reloadDirs()
        Task { @MainActor in AppDelegate.shared?.lib.scan() }
    }

    @objc private func rescan() {
        AppDelegate.shared?.lib.scan()
    }

    @objc private func connectPhone() {
        PhoneSetup.shared.present(from: window)
    }

    @objc private func saveGroups() {
        Config.shared.showGroups = groupsCheck.state == .on
        AppDelegate.shared?.applyFilter()
    }

    @objc private func saveLyrics() {
        Config.shared.lyricsEnabled = lyricsCheck.state == .on
        Config.shared.geniusToken = geniusField.stringValue
        AppDelegate.shared?.setLyricsVisible(Config.shared.lyricsEnabled)
    }

    @objc private func saveAI() {
        Config.shared.aiClaudePath = aiPathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        Config.shared.aiModel = aiModelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @objc private func saveFm() {
        Config.shared.fmEnabled = lastfmCheck.state == .on
        Config.shared.fmServer = serverField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        Config.shared.fmToken = tokenField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        statusLabel.stringValue = ""
        AppDelegate.shared?.updateFmStatus()
        Task { await FmServer.shared.flush() }
    }

    @objc private func testServer() {
        saveFm()
        statusLabel.stringValue = "перевірка…"
        Task {
            if let why = await FmServer.shared.check() {
                statusLabel.stringValue = "✗ \(why)"
            } else {
                statusLabel.stringValue = "✓ з'єднання та токен у порядку"
            }
        }
    }

    @objc private func openFmSite() {
        if let u = URL(string: FmServer.shared.baseURL) { NSWorkspace.shared.open(u) }
    }

    // MARK: table

    func numberOfRows(in tv: NSTableView) -> Int { Config.shared.libraryDirs.count }

    func tableView(_ tv: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let dirs = Config.shared.libraryDirs
        guard row < dirs.count else { return nil }
        let id = NSUserInterfaceItemIdentifier("dircell")
        let tf = (tv.makeView(withIdentifier: id, owner: self) as? NSTextField) ?? {
            let f = NSTextField(labelWithString: "")
            f.identifier = id
            f.font = .systemFont(ofSize: 12)
            return f
        }()
        tf.stringValue = dirs[row]
        return tf
    }
}