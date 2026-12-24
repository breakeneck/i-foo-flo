// CastServer: starts shared/cast_server.py on the music server over SSH (the way the
// scanner and notes.py run) and signs per-track URLs for it. Foundation only.
// Port of mobile/lib/src/ha/cast_server.dart.

import CryptoKit
import Foundation

struct CastError: Error, LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

/// Single-quote a string for the remote shell.
func castShellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

@MainActor
final class CastServer: CastUrls {
    /// Runs `command` on ssh host `host` with `input` on its stdin; returns stdout.
    typealias Runner = (_ host: String, _ command: String, _ input: Data) async throws -> String

    private let run: Runner
    private let script: () throws -> String
    private let deviceId: () -> String
    private let now: () -> Date
    let validity: TimeInterval

    private struct Info { let base: URL; let secret: String }
    private var infos: [String: Task<Info, Error>] = [:]

    init(run: @escaping Runner, script: @escaping () throws -> String, deviceId: @escaping () -> String,
         now: @escaping () -> Date = { Date() }, validity: TimeInterval = 24 * 3600) {
        self.run = run
        self.script = script
        self.deviceId = deviceId
        self.now = now
        self.validity = validity
    }

    /// Remote command; the script itself travels on stdin, so nothing but the root is on
    /// the command line.
    static func command(root: String) -> String { "python3 - \(castShellQuote(root))" }

    private func start(host: String, root: String) async throws -> Info {
        let out = try await run(host, Self.command(root: root), Data(try script().utf8))
        for line in out.split(separator: "\n").reversed() {
            let s = line.trimmingCharacters(in: .whitespaces)
            guard s.hasPrefix("{"), let d = s.data(using: .utf8),
                  let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let base = (j["base"] as? String).flatMap(URL.init(string:)),
                  let secret = j["secret"] as? String else { continue }
            return Info(base: base, secret: secret)
        }
        throw CastError("Сервер для колонки не відповів")
    }

    func url(for track: SpeakerTrack) async throws -> URL {
        let key = track.host + "|" + track.root
        let task: Task<Info, Error>
        if let t = infos[key] {
            task = t
        } else {
            let h = track.host, r = track.root
            task = Task { @MainActor in try await self.start(host: h, root: r) }
            infos[key] = task
        }
        let info: Info
        do { info = try await task.value } catch {
            infos[key] = nil
            throw error
        }
        let exp = Int(now().addingTimeInterval(validity).timeIntervalSince1970)
        return Self.sign(base: info.base, secret: info.secret, path: track.path, exp: exp, by: deviceId())
    }

    func invalidate() { infos = [:] }

    /// `<base>/<sig>/<exp>/<base64url(path)>.<ext>?by=<id>`, see cast_server.py.
    static func sign(base: URL, secret: String, path: String, exp: Int, by: String) -> URL {
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data("\(exp)\n\(path)".utf8), using: key)
            .map { String(format: "%02x", $0) }.joined()
        let name = Data(path.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var ext = ""
        if let dot = path.lastIndex(of: ".") {
            ext = String(path[path.index(after: dot)...]).lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        }
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.path = "/\(mac)/\(exp)/\(name)" + (ext.isEmpty ? "" : ".\(ext)")
        c.queryItems = [URLQueryItem(name: "by", value: by)]
        return c.url!
    }
}
