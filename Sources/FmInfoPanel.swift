// Reusable info popup: a panel with a WKWebView showing pages of our FM server.
// Links to the server navigate inside the panel; other hosts open in the browser.

import AppKit
import WebKit

@MainActor
final class FmInfoPanel: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = FmInfoPanel()

    private var panel: NSPanel?
    private var webView: WKWebView?
    private var titleObs: NSKeyValueObservation?

    func show(url: URL?) {
        guard let url else { return }
        if panel == nil { build() }
        webView?.load(URLRequest(url: url))
        panel?.makeKeyAndOrderFront(nil)
    }

    private func build() {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 720, height: 820),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow],
                        backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false
        p.title = "Статистика"
        p.hidesOnDeactivate = false
        p.isFloatingPanel = false
        p.center()
        p.setFrameAutosaveName("FmInfoPanel")
        let wv = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        p.contentView = wv
        titleObs = wv.observe(\.title, options: [.new]) { [weak p] view, _ in
            let t = view.title ?? ""
            Task { @MainActor in p?.title = t.isEmpty ? "Статистика" : t }
        }
        panel = p
        webView = wv
    }

    private func isOurs(_ url: URL) -> Bool {
        guard let host = URL(string: FmServer.shared.baseURL)?.host else { return false }
        return url.host == host
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        let scheme = url.scheme ?? ""
        if scheme == "about" || scheme == "blob" || scheme == "data" || isOurs(url) {
            if action.targetFrame == nil { webView.load(action.request); decisionHandler(.cancel) }
            else { decisionHandler(.allow) }
        } else if scheme == "http" || scheme == "https" || scheme == "mailto" {
            if action.navigationType == .linkActivated || action.targetFrame == nil {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)   // sub-resources / redirects of our page
            }
        } else {
            decisionHandler(.cancel)
        }
    }

    // window.open / target=_blank
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url {
            if isOurs(url) { webView.load(action.request) } else { NSWorkspace.shared.open(url) }
        }
        return nil
    }
}

// MARK: - clickable text (artist / album labels)

/// borderless link-style button: pointing hand, underline on hover
final class LinkButton: NSButton {
    private var area: NSTrackingArea?
    private var base = NSAttributedString()
    var linkColor: NSColor = .secondaryLabelColor { didSet { restyle(hover: false) } }
    var linkFont: NSFont = .systemFont(ofSize: 11) { didSet { restyle(hover: false) } }
    var text: String = "" { didSet { restyle(hover: false); isHidden = text.isEmpty } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        setButtonType(.momentaryChange)
        alignment = .left
        cell?.lineBreakMode = .byTruncatingTail
        setContentCompressionResistancePriority(NSLayoutConstraint.Priority(100), for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func restyle(hover: Bool) {
        var attrs: [NSAttributedString.Key: Any] = [.font: linkFont, .foregroundColor: linkColor]
        if hover { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        let ps = NSMutableParagraphStyle()
        ps.lineBreakMode = .byTruncatingTail
        attrs[.paragraphStyle] = ps
        attributedTitle = NSAttributedString(string: text, attributes: attrs)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = area { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(a)
        area = a
    }
    override func mouseEntered(with event: NSEvent) { restyle(hover: true) }
    override func mouseExited(with event: NSEvent) { restyle(hover: false) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
