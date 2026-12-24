// Lyrics pane rendering: the text, the playing line, the word popup and the
// AI panel under / next to it.
//
// The playing line is marked with layout-manager *temporary* attributes
// (colour only): the text storage never changes, so nothing reflows or jumps,
// and following the song is one smooth animated scroll.

import AppKit

extension AppDelegate {

    static let lyricActiveColor = NSColor.controlAccentColor

    static func lyricParagraph(spacing: CGFloat) -> NSParagraphStyle {
        let ps = NSMutableParagraphStyle()
        ps.lineSpacing = 2
        ps.paragraphSpacing = spacing
        return ps
    }

    /// the lyrics and their translation share one look (font, size, spacing)
    static func lyricAttributes(synced: Bool) -> [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 15, weight: synced ? .medium : .regular),
         .foregroundColor: synced ? NSColor.secondaryLabelColor : NSColor.labelColor,
         .paragraphStyle: lyricParagraph(spacing: synced ? 7 : 3)]
    }

    func setLyricsText(_ s: NSAttributedString) {
        lyricsActive = nil
        lyricsText.textStorage?.setAttributedString(s)
        lyricsText.setSelectedRange(NSRange(location: 0, length: 0))
        lyricsScroll.contentView.scroll(to: .zero)
        lyricsScroll.reflectScrolledClipView(lyricsScroll.contentView)
    }

    /// "…" while searching / "nothing found": quiet centred note
    func showLyricsPlaceholder(_ text: String) {
        lastLyricsIdx = -1
        let ps = NSMutableParagraphStyle()
        ps.alignment = .center
        ps.paragraphSpacingBefore = 40
        setLyricsText(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.tertiaryLabelColor, .paragraphStyle: ps]))
    }

    func renderLyrics(_ r: LyricsResult?) {
        lastLyricsIdx = -1
        wordPopover?.close()
        guard let r else { showLyricsPlaceholder("— нічого не знайшов —"); return }
        let synced = !r.synced.isEmpty
        let body = synced ? r.synced.map(\.text).joined(separator: "\n") : (r.plain ?? "")
        // synced: every line is dimmed, the playing one lights up; plain: normal text
        let s = NSMutableAttributedString(string: body, attributes: Self.lyricAttributes(synced: synced))
        s.append(NSAttributedString(string: "\n\n— \(r.source) —", attributes: [
            .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.tertiaryLabelColor]))
        setLyricsText(s)
        lastLyricsIdx = -2   // the next tick lights the current line
        if aiMode == .translation { renderAI() }   // same look as the lyrics just shown
    }

    func lyricsTick(_ cur: TimeInterval) {
        guard let r = currentLyrics, !r.synced.isEmpty, lyricsVisible else { return }
        let idx = r.synced.lastIndex { $0.time <= cur + 0.15 } ?? -1
        guard idx != lastLyricsIdx else { return }
        let first = lastLyricsIdx == -2
        lastLyricsIdx = idx
        let follow = Date() > lyricsUserScrollUntil
        highlightLyricsLine(idx, scroll: follow, animated: !first)
        highlightTranslationLine(idx, scroll: follow, animated: !first)
    }

    @objc func lyricsUserScrolled(_ n: Notification) {
        lyricsUserScrollUntil = Date().addingTimeInterval(5)
    }

    // MARK: line highlight + scroll

    func lyricLineCount() -> Int {
        guard let r = currentLyrics else { return 0 }
        return r.synced.isEmpty ? (r.plain ?? "").components(separatedBy: "\n").count : r.synced.count
    }

    func currentLyricLines() -> [String]? {
        guard let r = currentLyrics else { return nil }
        if !r.synced.isEmpty { return r.synced.map(\.text) }
        return r.plain.map { $0.components(separatedBy: "\n") }
    }

    private func mark(_ tv: NSTextView, old: NSRange?, new: NSRange?) {
        guard let lm = tv.layoutManager else { return }
        let len = (tv.string as NSString).length
        if let o = old, NSMaxRange(o) <= len { lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: o) }
        if let n = new, n.length > 0, NSMaxRange(n) <= len {
            lm.addTemporaryAttribute(.foregroundColor, value: Self.lyricActiveColor, forCharacterRange: n)
        }
    }

    /// light up the i-th lyric line (i < 0 = none) and bring it to the middle
    func highlightLyricsLine(_ i: Int, scroll: Bool = true, animated: Bool = true) {
        var r: NSRange?
        if i >= 0, i < lyricLineCount() { r = Self.lineRange(lyricsText.string as NSString, line: i) }
        mark(lyricsText, old: lyricsActive, new: r)
        lyricsActive = r
        if scroll, let r { scrollToCenter(lyricsText, r, animated: animated) }
    }

    /// same for the translation pane (only its aligned lines, notes untouched)
    func highlightTranslationLine(_ i: Int, scroll: Bool = true, animated: Bool = true) {
        guard aiMode == .translation, aiTransLines > 0 else { return }
        var r: NSRange?
        if i >= 0, i < aiTransLines { r = Self.lineRange(aiAnswer.string as NSString, line: i) }
        mark(aiAnswer, old: transActive, new: r)
        transActive = r
        if scroll, let r { scrollToCenter(aiAnswer, r, animated: animated, alignWith: lyricsText) }
    }

    /// `alignWith`: put the line at the same height on screen as the middle of
    /// that other text pane, so the original and the translation sit side by
    /// side even though the two panes differ in height.
    func scrollToCenter(_ tv: NSTextView, _ range: NSRange, animated: Bool = true,
                        alignWith other: NSTextView? = nil) {
        guard let lm = tv.layoutManager, let container = tv.textContainer,
              let sv = tv.enclosingScrollView, tv.window != nil else { return }
        let clip = sv.contentView
        let glyphs = lm.glyphRange(forCharacterRange: NSRange(location: range.location, length: max(1, range.length)),
                                   actualCharacterRange: nil)
        let rect = lm.boundingRect(forGlyphRange: glyphs, in: container)
        let maxY = max(0, tv.frame.height - clip.bounds.height)
        // distance from the top of this pane at which the line should sit
        var fromTop = clip.bounds.height / 2
        if let oclip = other?.enclosingScrollView?.contentView, oclip.window === tv.window {
            let mine = clip.convert(clip.bounds, to: nil), theirs = oclip.convert(oclip.bounds, to: nil)
            let d = mine.maxY - theirs.midY
            if d > 0, d < clip.bounds.height { fromTop = d }
        }
        let y = min(max(0, rect.midY + tv.textContainerInset.height - fromTop), maxY).rounded()
        guard abs(clip.bounds.origin.y - y) >= 1 else { return }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.45
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                clip.animator().setBoundsOrigin(NSPoint(x: 0, y: y))
            } completionHandler: {
                sv.reflectScrolledClipView(clip)
            }
        } else {
            clip.scroll(to: NSPoint(x: 0, y: y))
            sv.reflectScrolledClipView(clip)
        }
    }

    // MARK: word popup (click a lyric word → its translation)

    /// run `f` once the mouse button is up (NSTextView tracks the click in its own loop)
    func afterMouseUp(_ f: @escaping () -> Void, tries: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            if NSEvent.pressedMouseButtons & 1 != 0, tries < 300 { self.afterMouseUp(f, tries: tries + 1) }
            else { f() }
        }
    }

    /// the lyric word under a window point (nil = not on a word of the lyrics)
    func lyricWordRange(atWindowPoint wp: NSPoint) -> NSRange? {
        guard let lm = lyricsText.layoutManager, let tc = lyricsText.textContainer else { return nil }
        var p = lyricsText.convert(wp, from: nil)
        p.x -= lyricsText.textContainerOrigin.x
        p.y -= lyricsText.textContainerOrigin.y
        let gi = lm.glyphIndex(for: p, in: tc, fractionOfDistanceThroughGlyph: nil)
        guard gi < lm.numberOfGlyphs,
              lm.boundingRect(forGlyphRange: NSRange(location: gi, length: 1), in: tc).insetBy(dx: -1, dy: -1).contains(p)
        else { return nil }
        let ns = lyricsText.string as NSString
        let ci = lm.characterIndexForGlyph(at: gi)
        guard Self.lineIndex(ns, at: ci) < lyricLineCount() else { return nil }
        return Self.wordRange(ns, at: ci)
    }

    func firstLyricWordRange() -> NSRange? {
        let ns = lyricsText.string as NSString
        guard lyricLineCount() > 0 else { return nil }
        let from = lyricsActive?.location ?? 0
        for i in from..<min(ns.length, from + 400) { if let r = Self.wordRange(ns, at: i) { return r } }
        return nil
    }

    func lyricsWordClicked(range: NSRange) {
        let ns = lyricsText.string as NSString
        guard lyricsVisible, lyricsText.selectedRange().length == 0, NSMaxRange(range) <= ns.length,
              let song = aiSong, !song.title.isEmpty else { return }
        wordPopWord = ns.substring(with: range)
        wordPopRange = range
        Task { @MainActor in
            // the translation (and its glossary) may still only be in the file's tag
            if aiNotes[.translation]?.isEmpty != false || aiNotes[.words]?.isEmpty != false {
                await loadTagNotes(song)
            }
            guard aiSong?.key == song.key, wordPopRange == range,
                  NSMaxRange(range) <= (lyricsText.string as NSString).length else { return }
            // older translations came without a glossary — make it now, once
            if aiNotes[.translation]?.isEmpty == false, aiNotes[.words]?.isEmpty != false { generateNote(.words) }
            showWordPopup(range: range)
        }
    }

    func wordPopupText() -> (head: String, body: String) {
        let w = wordPopWord
        guard let song = aiSong else { return (w, "") }
        if let g = aiNotes[.words], !g.isEmpty {
            if wordsDict.src != g { wordsDict = (g, LyricsAI.parseWords(g)) }
            return (w, Self.wordTranslation(w, in: wordsDict.dict) ?? "цього слова немає в словнику пісні")
        }
        if aiRunning.contains(LyricsAI.Kind.words.rawValue + "|" + song.key) { return (w, "⏳ Claude складає послівний переклад…") }
        if aiNotes[.translation]?.isEmpty != false { return (w, "Спершу зроби «Переклад» — разом із ним з'явиться переклад кожного слова.") }
        return (w, "послівного перекладу немає (див. статус під текстом)")
    }

    func showWordPopup(range: NSRange) {
        guard let lm = lyricsText.layoutManager, let tc = lyricsText.textContainer else { return }
        wordPopover?.close()
        let vc = NSViewController()
        vc.view = NSView()
        wordPopLabel = nil
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.contentViewController = vc
        wordPopover = pop
        refreshWordPopup()
        let glyphs = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var rect = lm.boundingRect(forGlyphRange: glyphs, in: tc)
        rect.origin.x += lyricsText.textContainerOrigin.x
        rect.origin.y += lyricsText.textContainerOrigin.y
        // the text view is flipped: .minY is the word's top edge, so the hint opens
        // above the word and doesn't cover the lines still to be read
        pop.show(relativeTo: rect, of: lyricsText, preferredEdge: .minY)
    }

    /// popup text + size (also when the glossary arrives while it is open).
    /// The size is computed from the text and set explicitly: an auto-layout
    /// sized popover collapsed to a 24 pt sliver and looked empty.
    func refreshWordPopup() {
        guard let pop = wordPopover, let box = pop.contentViewController?.view else { return }
        let t = wordPopupText()
        let s = NSMutableAttributedString(string: t.head, attributes: [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.labelColor])
        if !t.body.isEmpty {
            s.append(NSAttributedString(string: "\n" + t.body, attributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        wordPopLabel?.removeFromSuperview()
        let label = NSTextField(labelWithAttributedString: s)
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        box.addSubview(label)
        wordPopLabel = label
        let r = s.boundingRect(with: NSSize(width: 300, height: 10_000),
                               options: [.usesLineFragmentOrigin, .usesFontLeading])
        let size = NSSize(width: max(90, ceil(r.width) + 30), height: ceil(r.height) + 24)
        box.setFrameSize(size)
        label.frame = NSRect(x: 14, y: 12, width: size.width - 26, height: ceil(r.height) + 2)
        pop.contentViewController?.preferredContentSize = size
        pop.contentSize = size
    }

    // MARK: AI panel (mode switch + rendering)

    @objc func aiSegClicked() {
        let seg = aiSeg.selectedSegment
        guard seg >= 0, seg < 3 else { return }
        let kind = LyricsAI.Kind.allCases[seg]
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
        for i in 0..<3 { aiSeg.setSelected(mode == LyricsAI.Kind.allCases[i], forSegment: i) }
        let show = mode != nil
        let side = mode.map { Config.shared.aiSideBySide($0.rawValue) } ?? false
        if aiSplit.isVertical != side {
            aiSplit.isVertical = side
            aiSplit.adjustSubviews()
        }
        aiLayoutButton.image = UI.symbol(side ? "rectangle.split.1x2" : "rectangle.split.2x1", 13)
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

    func renderAI() {
        guard let mode = aiMode, aiAnswer != nil else { return }
        let chat = mode == .chat
        aiInput.isHidden = !chat
        aiClearButton.isHidden = !chat
        aiGenButton.isHidden = chat
        transActive = nil
        aiTransLines = 0
        aiAnswer.textStorage?.setAttributedString(NSAttributedString())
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
                aiAppend("Спитай що завгодно про цю пісню. Історія питань зберігається (на сервері, не в файлі).\n", bold: true)
            }
            aiAnswer.scrollToEndOfDocument(nil)
            return
        }
        let note = aiNotes[mode] ?? ""
        aiGenButton.title = note.isEmpty ? "Згенерувати" : "Заново"
        aiGenButton.image = UI.symbol(note.isEmpty ? "sparkles" : "arrow.clockwise", 11)
        aiGenButton.isEnabled = !running && aiSong?.title.isEmpty == false
        if mode == .translation, !note.isEmpty {
            let t = Self.splitTranslation(note)
            aiTransLines = t.lines.count
            aiAnswer.textStorage?.append(NSAttributedString(
                string: t.lines.joined(separator: "\n") + "\n",
                attributes: Self.lyricAttributes(synced: currentLyrics?.synced.isEmpty == false)))
            if !t.notes.isEmpty { aiAppend("\n" + t.notes + "\n", bold: false) }
            // the hidden word glossary that comes with the translation
            let wordsRunning = aiSong.map { aiRunning.contains(LyricsAI.Kind.words.rawValue + "|" + $0.key) } ?? false
            if wordsRunning {
                aiAppend("\n⏳ складаю послівний переклад…\n", bold: true)
            } else if aiNotes[.words]?.isEmpty == false {
                aiAppend("\nПослівний переклад збережено — клікни будь-яке слово в тексті пісні.\n", bold: true)
            } else {
                aiAppend("\nПослівного перекладу ще немає — «Заново» зробить його разом із перекладом.\n", bold: true)
            }
            aiAnswer.scrollToBeginningOfDocument(nil)
            if lastLyricsIdx >= 0 { highlightTranslationLine(lastLyricsIdx, animated: false) }
            return
        }
        if !note.isEmpty {
            aiAppend(note + "\n", bold: false)
        } else if running {
            aiAppend("Claude працює… (результат збережеться)\n", bold: true)
        } else {
            aiAppend((mode == .translation ? "Перекладу" : "Тлумачення")
                     + " для цієї пісні ще немає — натисни «Згенерувати».\n", bold: true)
        }
        aiAnswer.scrollToBeginningOfDocument(nil)
    }
}

// click on a line in the lyrics or in the translation → the matching line lights
// up in both. The clicked pane stays put (no jump under the cursor); the other
// one scrolls to the same line.
extension AppDelegate: NSTextViewDelegate {
    func textViewDidChangeSelection(_ n: Notification) {
        guard let tv = n.object as? NSTextView, tv.selectedRange().length == 0,
              let ev = NSApp.currentEvent?.type, ev == .leftMouseDown || ev == .leftMouseUp else { return }
        let ns = tv.string as NSString
        let i = Self.lineIndex(ns, at: tv.selectedRange().location)
        if tv === lyricsText {
            guard i < lyricLineCount() else { return }
            highlightLyricsLine(i, scroll: false)
            highlightTranslationLine(i, scroll: true)
        } else if tv === aiAnswer, aiMode == .translation, i < aiTransLines {
            highlightTranslationLine(i, scroll: false)
            highlightLyricsLine(i, scroll: true)
        } else { return }
        lyricsUserScrollUntil = Date().addingTimeInterval(5)
    }
}
