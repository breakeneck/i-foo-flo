// "Підключити телефон" — one-QR setup for the Android client (docs/ANDROID_PLAN.md §3.1).
// Generates a dedicated ed25519 key pair, installs the public half on the server
// and shows a QR with the private key + connection settings. The private key lives
// only in a 0700 temp dir (deleted right away) and in memory until the sheet closes.

import AppKit
import CoreImage

// MARK: - pure helpers (no UI, no globals)

enum PhoneKit {
    struct KeyPair {
        let privatePEM: String
        let publicLine: String   // "ssh-ed25519 AAAA… comment"
        let comment: String
    }

    struct Failure: LocalizedError {
        let message: String
        init(_ m: String) { message = m }
        var errorDescription: String? { message }
    }

    static func keyComment(date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return "foofloo@" + f.string(from: date)
    }

    /// fields of `ssh -G <alias>` (lower-case key → first value)
    static func sshConfig(alias: String) -> [String: String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-G", alias]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        guard (try? p.run()) != nil else { return [:] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var r: [String: String] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2, r[String(parts[0])] == nil { r[String(parts[0])] = String(parts[1]) }
        }
        return r
    }

    /// ssh-keygen in a private temp dir; the dir is removed on every path
    static func generateKey(comment: String) throws -> KeyPair {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("foofloo-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("key")

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        p.arguments = ["-q", "-t", "ed25519", "-N", "", "-C", comment, "-f", file.path]
        let err = Pipe()
        p.standardOutput = Pipe()
        p.standardError = err
        do { try p.run() } catch { throw Failure("ssh-keygen не запустився: \(error.localizedDescription)") }
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure("ssh-keygen: код \(p.terminationStatus)" + (msg.isEmpty ? "" : " — \(msg)"))
        }
        guard let priv = try? String(contentsOf: file, encoding: .utf8),
              let pub = try? String(contentsOf: dir.appendingPathComponent("key.pub"), encoding: .utf8),
              priv.contains("BEGIN OPENSSH PRIVATE KEY") else {
            throw Failure("ssh-keygen не створив ключ")
        }
        return KeyPair(privatePEM: priv,
                       publicLine: pub.trimmingCharacters(in: .whitespacesAndNewlines),
                       comment: comment)
    }

    /// remote command: append the restricted key line to authorized_keys
    static func installCommand(publicLine: String) -> String {
        let line = "restrict " + publicLine
        let f = "~/.ssh/authorized_keys"
        return "mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch \(f) && "
            + "{ [ -z \"$(tail -c1 \(f))\" ] || echo >> \(f); } && "
            + "printf '%s\\n' \(sqt(line)) >> \(f) && chmod 600 \(f)"
    }

    static func payload(host: String, port: Int, user: String, root: String,
                        key: String, fmServer: String, fmToken: String) -> String? {
        let obj: [String: Any] = ["v": 1, "host": host, "port": port, "user": user, "root": root,
                                  "key": key, "fmServer": fmServer, "fmToken": fmToken]
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])
        else { return nil }
        return String(data: d, encoding: .utf8)
    }

    struct QR {
        let image: NSImage
        let cgImage: CGImage
        let modules: Int
        let level: String
    }

    /// QR with white quiet zone, nearest-neighbour upscale, at least `minPoints` pt (drawn at 2x pixels)
    static func qr(for text: String, minPoints: Int = 440) -> QR? {
        let data = Data(text.utf8)
        for level in ["M", "L"] {
            guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
            f.setValue(data, forKey: "inputMessage")
            f.setValue(level, forKey: "inputCorrectionLevel")
            guard let ci = f.outputImage else { continue }
            let ctx = CIContext(options: [.useSoftwareRenderer: true])
            guard let small = ctx.createCGImage(ci, from: ci.extent) else { continue }
            let n = small.width                       // 1 px per module
            let quiet = 4
            let total = n + 2 * quiet
            let pt = max(1, Int((Double(minPoints) / Double(total)).rounded(.up)))
            let px = pt * 2                           // pixels per module (retina)
            let side = total * px
            guard let cg = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                     bitmapInfo: CGImageAlphaInfo.none.rawValue) else { continue }
            cg.setFillColor(gray: 1, alpha: 1)
            cg.fill(CGRect(x: 0, y: 0, width: side, height: side))
            cg.interpolationQuality = .none
            cg.draw(small, in: CGRect(x: quiet * px, y: quiet * px, width: n * px, height: n * px))
            guard let out = cg.makeImage() else { continue }
            let size = NSSize(width: total * pt, height: total * pt)
            return QR(image: NSImage(cgImage: out, size: size), cgImage: out, modules: n, level: level)
        }
        return nil
    }
}

// MARK: - sheet

@MainActor
final class PhoneSetup: NSObject {
    static let shared = PhoneSetup()

    private var sheet: NSWindow?
    private weak var parent: NSWindow?
    private var hostField: NSTextField!
    private var portField: NSTextField!
    private var userField: NSTextField!
    private var rootField: NSTextField!
    private var errorLabel: NSTextField!
    private var qrView: NSImageView!
    private var commentLabel: NSTextField!
    private var noteLabel: NSTextField!
    private var makeBtn: NSButton!
    private var stack: NSStackView!
    private var qrSize: NSLayoutConstraint?
    private var busy = false

    func present(from window: NSWindow?) {
        guard sheet == nil else { return }
        parent = window
        build()
        prefill()
        if let window { window.beginSheet(sheet!, completionHandler: nil) }
        else { sheet?.makeKeyAndOrderFront(nil) }
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 260),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.title = "Підключити телефон"

        hostField = NSTextField(string: "")
        hostField.placeholderString = "зовнішня адреса сервера"
        portField = NSTextField(string: "")
        portField.placeholderString = "22"
        userField = NSTextField(string: "")
        rootField = NSTextField(string: "")
        rootField.placeholderString = "/шлях/до/Music"
        hostField.widthAnchor.constraint(greaterThanOrEqualToConstant: 360).isActive = true
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Адреса SSH для телефона:"), hostField],
            [NSTextField(labelWithString: "Порт:"), portField],
            [NSTextField(labelWithString: "Користувач:"), userField],
            [NSTextField(labelWithString: "Корінь бібліотеки:"), rootField],
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill

        let hint = NSTextField(wrappingLabelWithString:
            "Це адреса, за якою телефон підключається до сервера (зазвичай зовнішня, а не локальна, "
            + "яку використовує Mac).")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor

        errorLabel = NSTextField(wrappingLabelWithString: "")
        errorLabel.textColor = .systemRed
        errorLabel.font = .systemFont(ofSize: 12)
        errorLabel.isHidden = true

        qrView = NSImageView()
        qrView.imageScaling = .scaleProportionallyUpOrDown
        qrView.isHidden = true
        qrView.translatesAutoresizingMaskIntoConstraints = false

        commentLabel = NSTextField(labelWithString: "")
        commentLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        commentLabel.isSelectable = true
        commentLabel.isHidden = true
        noteLabel = NSTextField(wrappingLabelWithString:
            "Ключ додано в authorized_keys на сервері. Щоб відкликати, видаліть рядок з цим коментарем.")
        noteLabel.font = .systemFont(ofSize: 11)
        noteLabel.textColor = .secondaryLabelColor
        noteLabel.isHidden = true

        makeBtn = NSButton(title: "Створити QR", target: self, action: #selector(generate))
        makeBtn.bezelStyle = .rounded
        makeBtn.keyEquivalent = "\r"
        let closeBtn = NSButton(title: "Закрити", target: self, action: #selector(close))
        closeBtn.bezelStyle = .rounded
        closeBtn.keyEquivalent = "\u{1b}"
        let btnRow = NSStackView(views: [NSView(), closeBtn, makeBtn])
        btnRow.orientation = .horizontal

        stack = NSStackView(views: [grid, hint, errorLabel, qrView, commentLabel, noteLabel, btnRow])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for v in [hint, errorLabel!, noteLabel!, btnRow] {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        }
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
        w.contentView = content
        resize()
        sheet = w
    }

    private func resize() {
        guard let w = sheet, let c = w.contentView else { return }
        c.layoutSubtreeIfNeeded()
        w.setContentSize(NSSize(width: 560, height: c.fittingSize.height))
    }

    private func prefill() {
        let cfg = Config.shared
        hostField.stringValue = cfg.phoneHost
        portField.stringValue = cfg.phonePort > 0 ? String(cfg.phonePort) : ""
        userField.stringValue = cfg.phoneUser
        rootField.stringValue = cfg.phoneRoot
        guard cfg.phoneHost.isEmpty || cfg.phoneUser.isEmpty || cfg.phoneRoot.isEmpty,
              let r = cfg.libraryDirs.lazy.compactMap({ parseSftp($0) }).first else { return }
        let alias = r.host
        if rootField.stringValue.isEmpty { rootField.stringValue = r.path }
        Task {
            let c = await Task.detached { PhoneKit.sshConfig(alias: alias) }.value
            if hostField.stringValue.isEmpty { hostField.stringValue = c["hostname"] ?? alias }
            if portField.stringValue.isEmpty { portField.stringValue = c["port"] ?? "22" }
            if userField.stringValue.isEmpty { userField.stringValue = c["user"] ?? "" }
        }
    }

    private func showError(_ s: String) {
        errorLabel.stringValue = s
        errorLabel.isHidden = s.isEmpty
        resize()
    }

    @objc private func generate() {
        guard !busy else { return }
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = userField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = rootField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let portText = portField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = portText.isEmpty ? 22 : (Int(portText) ?? 0)
        guard !host.isEmpty, !user.isEmpty, !root.isEmpty else {
            showError("Заповніть адресу, користувача й корінь бібліотеки."); return
        }
        guard (1...65535).contains(port) else { showError("Некоректний порт."); return }
        guard let alias = Config.shared.libraryDirs.lazy.compactMap({ parseSftp($0) }).first?.host else {
            showError("У бібліотеці немає sftp:// теки, щоб додати ключ на сервер."); return
        }
        let cfg = Config.shared
        cfg.phoneHost = host; cfg.phonePort = port; cfg.phoneUser = user; cfg.phoneRoot = root
        let fmServer = cfg.fmServer.trimmingCharacters(in: .whitespacesAndNewlines)

        busy = true
        makeBtn.isEnabled = false
        showError("")
        hideQR()
        Task {
            defer { busy = false; makeBtn.isEnabled = true }
            do {
                let comment = PhoneKit.keyComment()
                let key = try await Task.detached { try PhoneKit.generateKey(comment: comment) }.value
                do {
                    _ = try await Ssh.run(host: alias, command: PhoneKit.installCommand(publicLine: key.publicLine))
                } catch {
                    throw PhoneKit.Failure("Не вдалося додати ключ на сервер: \(error.localizedDescription)")
                }
                guard let text = PhoneKit.payload(host: host, port: port, user: user, root: root,
                                                  key: key.privatePEM,
                                                  fmServer: fmServer.isEmpty ? FmServer.defaultBase : fmServer,
                                                  fmToken: cfg.fmToken),
                      let qr = PhoneKit.qr(for: text) else {
                    throw PhoneKit.Failure("Не вдалося побудувати QR")
                }
                guard sheet != nil else { return }   // closed while working
                qrView.image = qr.image
                qrSize?.isActive = false
                qrSize = qrView.widthAnchor.constraint(equalToConstant: qr.image.size.width)
                qrSize?.isActive = true
                qrView.heightAnchor.constraint(equalTo: qrView.widthAnchor).isActive = true
                qrView.isHidden = false
                commentLabel.stringValue = key.comment
                commentLabel.isHidden = false
                noteLabel.isHidden = false
                resize()
            } catch {
                guard sheet != nil else { return }
                showError(error.localizedDescription)
            }
        }
    }

    private func hideQR() {
        qrView?.image = nil
        qrView?.isHidden = true
        commentLabel?.isHidden = true
        noteLabel?.isHidden = true
    }

    @objc private func close() {
        hideQR()
        guard let s = sheet else { return }
        sheet = nil
        if let p = parent { p.endSheet(s) }
        s.orderOut(nil)
    }
}
