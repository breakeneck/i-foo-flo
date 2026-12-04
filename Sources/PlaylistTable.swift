// Playlist table: filtering/sorting and the rows themselves.

import AppKit

extension AppDelegate {

    func applyFilter() {
        let selKey = track(forRow: table?.selectedRow ?? -1).map(trackKey)
        let q = search.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        let ff = folderFilter
        filtered = lib.tracks.filter { t in
            if let ff = ff, t.dirPath != ff && !t.dirPath.hasPrefix(ff + "/") { return false }
            if q.isEmpty { return true }
            return t.title.lowercased().contains(q) || t.artist.lowercased().contains(q)
                || t.album.lowercased().contains(q)
        }
        if let key = sortKey {
            let asc = sortAsc
            if key == "plays" {
                filtered.sort { asc ? ($0.playcount ?? -1) < ($1.playcount ?? -1) : ($0.playcount ?? -1) > ($1.playcount ?? -1) }
            } else if key == "dur" {
                filtered.sort { asc ? $0.duration < $1.duration : $0.duration > $1.duration }
            } else {
                filtered.sort { a, b in
                    let va: String, vb: String
                    switch key {
                    case "artist": va = a.artist; vb = b.artist
                    case "album":  va = a.album;  vb = b.album
                    case "path":   va = a.fullPath; vb = b.fullPath
                    case "love":   va = a.loved == true ? "1" : "0"
                                  vb = b.loved == true ? "1" : "0"
                    default:       va = a.title;  vb = b.title
                    }
                    let c = va.localizedStandardCompare(vb)
                    return asc ? c == .orderedAscending : c == .orderedDescending
                }
            }
        } else {
            // default view: by FULL path — the same order as the folder tree;
            // localizedStandardCompare keeps natural 01<02
            filtered.sort { a, b in
                a.fullPath.localizedStandardCompare(b.fullPath) == .orderedAscending
            }
        }
        rebuildRows()
        // the playing track keeps its place in the (new) list — next/prev go from there
        queueIndex = currentPlayingKey.flatMap { k in filtered.firstIndex { trackKey($0) == k } } ?? -1
        table?.reloadData()
        // the selection follows the track, not the row number
        if let sk = selKey, let fi = filtered.firstIndex(where: { trackKey($0) == sk }),
           let r = row(forFilteredIndex: fi) {
            table?.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
        } else {
            table?.deselectAll(nil)
        }
    }

    /// redraw what is on screen (marker / stats changed, the rows did not)
    func reloadTableKeepingSelection() {
        guard let table else { return }
        let vis = table.rows(in: table.visibleRect)
        guard vis.length > 0, table.numberOfColumns > 0 else { return }
        table.reloadData(forRowIndexes: IndexSet(integersIn: vis.location..<NSMaxRange(vis)),
                         columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
    }

    func setSort(_ key: String?, asc: Bool) {
        sortKey = key
        sortAsc = asc
        Config.shared.sortKey = key
        Config.shared.sortAsc = asc
        updateSortIndicators()
        applyFilter()
    }

    // playlist settings: right click on the column headers
    static let sortNames: [(key: String, name: String)] = [
        ("title", "Назва"), ("artist", "Артист"), ("album", "Альбом"), ("dur", "Час"),
        ("plays", "Прослуховування"), ("love", "Лайки"), ("path", "Шлях")]

    func buildHeaderMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ sel: Selector?, on: Bool = false, obj: Any? = nil) {
            let it = menu.addItem(withTitle: title, action: sel, keyEquivalent: "")
            it.target = self
            it.state = on ? .on : .off
            it.representedObject = obj
        }
        let cur = Self.sortNames.first { $0.key == sortKey }?.name
        add("Сортування: " + (cur.map { "\($0) \(sortAsc ? "↑" : "↓")" } ?? "порядок файлів"), nil)
        menu.addItem(.separator())
        add("Порядок файлів (типовий)", #selector(sortFromMenu(_:)), on: sortKey == nil, obj: "")
        for s in Self.sortNames { add(s.name, #selector(sortFromMenu(_:)), on: sortKey == s.key, obj: s.key) }
        menu.addItem(.separator())
        add("За зростанням ↑", #selector(sortDirFromMenu(_:)), on: sortAsc, obj: true)
        add("За спаданням ↓", #selector(sortDirFromMenu(_:)), on: !sortAsc, obj: false)
        menu.addItem(.separator())
        add("Групувати за папками", #selector(toggleGroups), on: Config.shared.showGroups)
        add("Залишати групи при сортуванні за колонкою", #selector(toggleKeepGroups),
            on: Config.shared.keepGroupsWhenSorted)
        if Config.shared.showGroups, !groupsShown {
            add("   групи сховано: список відсортовано за колонкою", nil)
        }
    }

    @objc func sortFromMenu(_ it: NSMenuItem) {
        let k = it.representedObject as? String ?? ""
        setSort(k.isEmpty ? nil : k, asc: k.isEmpty ? true : sortAsc)
    }

    @objc func sortDirFromMenu(_ it: NSMenuItem) {
        setSort(sortKey ?? "path", asc: it.representedObject as? Bool ?? true)
    }

    @objc func toggleGroups() {
        Config.shared.showGroups.toggle()
        applyFilter()
    }

    @objc func toggleKeepGroups() {
        Config.shared.keepGroupsWhenSorted.toggle()
        applyFilter()
    }

    func updateSortIndicators() {
        for c in table.tableColumns {
            let on = c.identifier.rawValue == sortKey
            table.setIndicatorImage(on ? NSImage(named: sortAsc ? "NSAscendingSortIndicator" : "NSDescendingSortIndicator") : nil,
                                    in: c)
        }
    }
}

extension AppDelegate: NSTableViewDataSource, NSTableViewDelegate {

    func numberOfRows(in tv: NSTableView) -> Int { rows.count }

    func tableView(_ tv: NSTableView, heightOfRow row: Int) -> CGFloat { 24 }

    func tableView(_ tv: NSTableView, shouldSelectRow row: Int) -> Bool {
        if row < rows.count, case .header = rows[row] { return false }
        return true
    }

    /// a group header is an ordinary row (same height, no AppKit section
    /// padding) whose row view draws the folder name across all columns
    func tableView(_ tv: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard row < rows.count, case .header(let folder) = rows[row] else { return nil }
        let id = NSUserInterfaceItemIdentifier("grouprow")
        let rv = (tv.makeView(withIdentifier: id, owner: self) as? GroupRowView) ?? {
            let v = GroupRowView()
            v.identifier = id
            return v
        }()
        rv.label.stringValue = folder
        rv.onInfo = { [weak self, weak rv, weak tv] in
            guard let self, let rv, let tv else { return }
            let r = tv.row(for: rv)
            if r >= 0 { self.showGroupInfo(row: r) }
        }
        return rv
    }

    func tableViewSelectionDidChange(_ n: Notification) {
        // accent-coloured cells (playing row, heart) switch to the selection colour
        if (n.object as? NSTableView) === table { reloadTableKeepingSelection() }
    }

    func tableView(_ tv: NSTableView, didClick col: NSTableColumn) {
        let key = col.identifier.rawValue
        if sortKey == key {
            if sortAsc { setSort(key, asc: false) }
            else { setSort(nil, asc: true) }   // third click: back to file order
        } else {
            setSort(key, asc: true)
        }
    }

    func tableView(_ tv: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        if case .header = rows[row] { return nil }   // drawn by its GroupRowView
        guard let fi = filteredIndex(forRow: row), let id = col?.identifier.rawValue else { return nil }
        let t = filtered[fi]
        let key = trackKey(t)
        let playing = key == currentPlayingKey
        let selected = tv.selectedRowIndexes.contains(row)
        let text: String
        switch id {
        case "love": text = t.loved == true ? "♥" : ""
        case "title":
            let pos = queue.positions(of: key, keyOf: trackKey)
            text = (pos.isEmpty ? "" : pos.map { "[\($0)]" }.joined() + " ") + t.title
        case "artist": text = t.artist
        case "album": text = t.album
        case "dur": text = t.duration > 0 ? fmt(t.duration) : ""
        case "plays": text = (t.playcount ?? 0) > 0 ? String(t.playcount!) : ""
        case "path": text = t.fullPath
        default: text = ""
        }
        let cellId = NSUserInterfaceItemIdentifier("cell-" + id)
        let tf = (tv.makeView(withIdentifier: cellId, owner: self) as? NSTextField) ?? {
            let f = NSTextField(labelWithString: "")
            f.identifier = cellId
            f.lineBreakMode = id == "path" ? .byTruncatingMiddle : .byTruncatingTail
            f.alignment = id == "dur" || id == "plays" ? .right : (id == "love" ? .center : .left)
            return f
        }()
        let numeric = id == "dur" || id == "plays"
        if playing && id == "title" { tf.font = .systemFont(ofSize: 13, weight: .semibold) }
        else if numeric { tf.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular) }
        else { tf.font = .systemFont(ofSize: id == "title" ? 13 : 12) }
        // on the selection highlight only system label colours stay readable
        if selected { tf.textColor = id == "title" ? .labelColor : .secondaryLabelColor }
        else if id == "love" { tf.textColor = .systemPink }
        else if playing { tf.textColor = .controlAccentColor }
        else { tf.textColor = id == "title" ? .labelColor : .secondaryLabelColor }
        tf.stringValue = text
        return tf
    }
}

/// folder header row: a normal-height row with the folder name over all columns
final class GroupRowView: NSTableRowView {
    let label = NSTextField(labelWithString: "")
    /// "ⓘ" at the right end: album info popup
    var onInfo: (() -> Void)?

    @objc private func infoTapped() { onInfo?() }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let infoBtn = NSButton(image: UI.symbol("info.circle", 12), target: self, action: #selector(infoTapped))
        infoBtn.isBordered = false
        infoBtn.contentTintColor = .secondaryLabelColor
        infoBtn.toolTip = "Інформація про альбом"
        infoBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(infoBtn)
        NSLayoutConstraint.activate([
            infoBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            infoBtn.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        let icon = NSImageView(image: UI.symbol("folder.fill", 11))
        icon.contentTintColor = .tertiaryLabelColor
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingMiddle
        for v in [icon, label] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -40),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func drawBackground(in dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.05).setFill()
        bounds.fill()
    }
}

final class OpaqueHeaderView: NSTableHeaderView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        super.draw(dirtyRect)
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
    }
}
