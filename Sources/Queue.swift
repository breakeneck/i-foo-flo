// Playback queue (foobar-style): tracks added with ⌘Q / context menu play
// next, in order, before the playlist continues. Shown under the playlist.

import AppKit

@MainActor
final class QueueController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private(set) var items: [Track] = []
    let view: NSStackView
    private let header: NSTextField
    private let table: NSTableView
    private let scroll: NSScrollView

    /// play this queued track now (it has already been removed from the queue)
    var onPlay: ((Track) -> Void)?
    /// queue contents changed (playlist re-marks queued rows, state is saved)
    var onChange: (() -> Void)?

    override init() {
        header = NSTextField(labelWithString: "")
        header.font = .systemFont(ofSize: 11, weight: .semibold)
        table = NSTableView()
        scroll = NSScrollView()
        view = NSStackView()
        super.init()
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("q"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil
        table.rowSizeStyle = .small
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(playClicked)
        let menu = NSMenu()
        menu.addItem(withTitle: "Грати зараз", action: #selector(playClicked), keyEquivalent: "")
        menu.addItem(withTitle: "Прибрати з черги", action: #selector(removeSelected), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Очистити чергу", action: #selector(clear), keyEquivalent: "")
        for it in menu.items { it.target = self }
        table.menu = menu
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .lineBorder
        scroll.heightAnchor.constraint(equalToConstant: 110).isActive = true
        let clearBtn = NSButton(title: "Очистити", target: self, action: #selector(clear))
        clearBtn.bezelStyle = .rounded
        clearBtn.controlSize = .small
        let top = NSStackView(views: [header, NSView(), clearBtn])
        top.spacing = 6
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 2
        view.addArrangedSubview(top)
        view.addArrangedSubview(scroll)
        top.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
        scroll.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
        view.setContentHuggingPriority(.required, for: .vertical)
        refresh()
    }

    func add(_ tracks: [Track], key: (Track) -> String) {
        items.append(contentsOf: tracks)
        refresh()
        table.scrollRowToVisible(items.count - 1)
        onChange?()
    }

    func set(_ tracks: [Track]) { items = tracks; refresh() }

    /// take the next queued track (nil = queue empty → playlist continues)
    func pop() -> Track? {
        guard !items.isEmpty else { return nil }
        let t = items.removeFirst()
        refresh()
        onChange?()
        return t
    }

    /// 1-based queue positions of a track (a file can be queued twice)
    func positions(of key: String, keyOf: (Track) -> String) -> [Int] {
        items.indices.filter { keyOf(items[$0]) == key }.map { $0 + 1 }
    }

    /// tags were edited → keep queued copies in sync
    func update(key: String, keyOf: (Track) -> String, with t: Track) {
        for i in items.indices where keyOf(items[i]) == key { items[i] = t }
        table.reloadData()
    }

    private func refresh() {
        header.stringValue = "Черга: \(items.count)"
        view.isHidden = items.isEmpty
        table.reloadData()
    }

    @objc private func playClicked() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard row >= 0, row < items.count else { return }
        let t = items.remove(at: row)
        refresh()
        onChange?()
        onPlay?(t)
    }

    @objc func removeSelected() {
        var rows = table.selectedRowIndexes
        if table.clickedRow >= 0, !rows.contains(table.clickedRow) { rows = IndexSet(integer: table.clickedRow) }
        guard !rows.isEmpty else { return }
        for r in rows.reversed() where r < items.count { items.remove(at: r) }
        refresh()
        onChange?()
    }

    @objc func clear() {
        items = []
        refresh()
        onChange?()
    }

    /// Delete/Backspace in the queue table removes the selection
    func handlesKey(_ ev: NSEvent) -> Bool {
        guard table.window?.firstResponder === table,
              ev.keyCode == 51 || ev.keyCode == 117 else { return false }
        removeSelected()
        return true
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("qcell")
        let tf = tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField ?? {
            let f = NSTextField(labelWithString: "")
            f.identifier = id
            f.font = .systemFont(ofSize: 12)
            f.lineBreakMode = .byTruncatingTail
            return f
        }()
        let t = items[row]
        tf.stringValue = "\(row + 1).  " + (t.artist.isEmpty ? t.title : "\(t.artist) — \(t.title)")
        return tf
    }
}
