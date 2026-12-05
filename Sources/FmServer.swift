// FM server client — our own scrobble/stats service (replaces Last.fm).
// Scrobbles and loves go through an offline queue (FmCache.pending) and are
// flushed FIFO; the local FmCache is the instant-UI mirror of server stats.

import Foundation

// strip '01. ' / '07 - ' track-number prefixes and trailing '(1999)' year —
// the server and lyrics sites don't index those
func cleanQueryTitle(_ s: String) -> String {
    var t = s
    if let r = t.range(of: "^\\s*\\d{1,3}\\s*[.\\-_]\\s*", options: .regularExpression) {
        t.removeSubrange(r)
    }
    if let r = t.range(of: "\\s*\\((?:19|20)\\d{2}\\)\\s*$", options: .regularExpression) {
        t.removeSubrange(r)
    }
    return t.trimmingCharacters(in: .whitespaces)
}

@MainActor
final class FmServer {
    static let shared = FmServer()
    static let defaultBase = "https://lastfm.iskcon.lutsk.ua"

    enum Status { case idle, ok, unreachable, authFailed }
    private(set) var status: Status = .idle
    /// status or queue length changed (status pill)
    var onStatus: (() -> Void)?
    /// server stats were pulled into the local cache (rehydrate the table)
    var onStatsPulled: (() -> Void)?

    private var flushing = false
    private var syncing = false
    private var timer: Timer?

    var isEnabled: Bool { Config.shared.fmEnabled && !Config.shared.fmToken.isEmpty }
    var pendingCount: Int { FmCache.shared.pendingCount() }

    var baseURL: String {
        var b = Config.shared.fmServer.trimmingCharacters(in: .whitespacesAndNewlines)
        if b.isEmpty { b = Self.defaultBase }
        while b.hasSuffix("/") { b.removeLast() }
        return b
    }

    // MARK: web pages (popup)

    static func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters:
            CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) ?? s
    }
    func artistPage(_ artist: String) -> URL? {
        URL(string: baseURL + "/artist/" + Self.encode(artist) + "?embed=1")
    }
    func albumPage(artist: String, album: String) -> URL? {
        URL(string: baseURL + "/album/" + Self.encode(artist) + "/" + Self.encode(album) + "?embed=1")
    }
    func trackPage(artist: String, title: String) -> URL? {
        URL(string: baseURL + "/track/" + Self.encode(artist) + "/" + Self.encode(cleanQueryTitle(title)) + "?embed=1")
    }

    // MARK: HTTP

    private func setStatus(_ s: Status) {
        if s != status { status = s }
        onStatus?()
    }

    /// returns (HTTP status, body) or nil on a network failure; updates `status`
    private func request(_ method: String, _ path: String, query: [String: String] = [:],
                         body: [String: Any]? = nil, auth: Bool = true,
                         timeout: TimeInterval = 20) async -> (Int, Data)? {
        guard var comps = URLComponents(string: baseURL + path) else { return nil }
        if !query.isEmpty { comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        if auth { req.setValue("Bearer " + Config.shared.fmToken, forHTTPHeaderField: "Authorization") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else {
            setStatus(.unreachable)
            return nil
        }
        switch http.statusCode {
        case 200..<300: setStatus(.ok)
        case 401: setStatus(.authFailed)
        // 404 is never a real answer of our API: the domain is routed to something else
        case 404, 500...: setStatus(.unreachable)
        default: onStatus?()
        }
        return (http.statusCode, data)
    }

    // MARK: now playing / scrobble / love

    func updateNowPlaying(artist: String, title: String, album: String, duration: Int) {
        guard isEnabled else { return }
        Task {
            _ = await request("POST", "/api/nowplaying", body: [
                "artist": artist, "title": cleanQueryTitle(title), "album": album, "duration": duration])
        }
    }

    /// queue a scrobble (the caller already bumped the local playcount)
    func scrobble(artist: String, title: String, album: String, start: Date, duration: Int) {
        guard isEnabled else { return }
        FmCache.shared.enqueue(kind: "scrobble", payload: [
            "artist": artist, "title": cleanQueryTitle(title), "album": album,
            "ts": Int(start.timeIntervalSince1970), "duration": duration])
        onStatus?()
        Task { await flush() }
    }

    /// local cache is updated at once; the server learns via the queue
    func setLoved(_ track: Track, loved: Bool, completion: @escaping @MainActor (Bool) -> Void) {
        guard isEnabled else { completion(false); return }
        FmCache.shared.set(artist: track.artist, title: track.title, playcount: nil, loved: loved)
        FmCache.shared.enqueue(kind: "love", payload: [
            "artist": track.artist, "title": cleanQueryTitle(track.title), "loved": loved])
        onStatus?()
        completion(true)
        Task { await flush() }
    }

    // MARK: queue flush (FIFO)

    private static func endpoint(for kind: String) -> String? {
        switch kind {
        case "scrobble": return "/api/scrobble"
        case "love": return "/api/love"
        default: return nil
        }
    }

    func flush() async {
        guard isEnabled, !flushing else { return }
        flushing = true
        defer { flushing = false; onStatus?() }
        while let item = FmCache.shared.firstPending() {
            guard let path = Self.endpoint(for: item.kind) else {
                print("fm queue: unknown kind \(item.kind), dropped")
                FmCache.shared.removePending(id: item.id)
                continue
            }
            guard let (code, _) = await request("POST", path, body: item.payload) else { return }
            if (200..<300).contains(code) {
                FmCache.shared.removePending(id: item.id)
            } else if code == 401 || code == 404 || code == 429 || code >= 500 {
                return   // retry later, keep order
            } else {
                print("fm queue: \(item.kind) rejected with \(code), dropped")
                FmCache.shared.removePending(id: item.id)
            }
        }
    }

    /// flush now and then every ~5 minutes
    func startFlushTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.flush() }
        }
    }

    // MARK: launch sync

    private func key(_ a: String, _ t: String) -> String { a.lowercased() + "\u{1}" + t.lowercased() }

    /// import local history once, flush the queue, then pull server stats into the cache
    func syncOnLaunch() async {
        guard isEnabled, !syncing else { return }
        syncing = true
        defer { syncing = false }

        if !UserDefaults.standard.bool(forKey: "fm.migrated") {
            // queued scrobbles are already +1 in the local cache; the queue will
            // send them itself, so don't count them twice in the import
            var queued: [String: Int] = [:]
            for p in FmCache.shared.pendingItems() where p.kind == "scrobble" {
                queued[key(p.payload["artist"] as? String ?? "", p.payload["title"] as? String ?? ""), default: 0] += 1
            }
            var merged: [String: [String: Any]] = [:]
            for r in FmCache.shared.all() {
                let t = cleanQueryTitle(r.title)
                let k = key(r.artist, t)
                let pc = max(0, r.playcount - (queued[k] ?? 0))
                if pc == 0 && !r.loved { continue }
                if let old = merged[k] {
                    merged[k] = ["artist": r.artist, "title": t,
                                 "playcount": max(old["playcount"] as? Int ?? 0, pc),
                                 "loved": (old["loved"] as? Bool ?? false) || r.loved]
                } else {
                    merged[k] = ["artist": r.artist, "title": t, "playcount": pc, "loved": r.loved]
                }
            }
            let rows = Array(merged.values)
            var allOK = true
            var i = 0
            while i < rows.count {
                let chunk = Array(rows[i..<min(i + 1000, rows.count)])
                guard let (code, data) = await request("POST", "/api/import", body: ["tracks": chunk],
                                                       timeout: 60),
                      (200..<300).contains(code),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (obj["imported"] as? Int) == chunk.count else { allOK = false; break }
                i += 1000
            }
            if allOK { UserDefaults.standard.set(true, forKey: "fm.migrated") }
            else { print("fm import failed or count mismatch, will retry next launch"); return }   // server not ready: retry the whole sync next launch
        }

        await flush()
        guard FmCache.shared.pendingCount() == 0 else { return }   // would pull stale numbers
        guard let (code, data) = await request("GET", "/api/stats", timeout: 60),
              (200..<300).contains(code),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tracks = obj["tracks"] as? [[String: Any]] else { return }
        let rows = tracks.compactMap { t -> (artist: String, title: String, playcount: Int, loved: Bool)? in
            guard let a = t["artist"] as? String, let ti = t["title"] as? String else { return nil }
            return (a, ti, (t["playcount"] as? Int) ?? 0, (t["loved"] as? Bool) ?? false)
        }
        guard !rows.isEmpty else { return }   // empty answer: ignore entirely
        FmCache.shared.mergeFromServer(rows)
        print("fm stats pulled: \(rows.count) tracks")
        onStatsPulled?()
    }

    // MARK: per-track info

    /// cached stats; when unknown (or `force`) asks GET /api/track
    func info(for track: Track, force: Bool = false) async -> (playcount: Int, loved: Bool)? {
        guard isEnabled else { return nil }
        if !force, let c = FmCache.shared.get(artist: track.artist, title: track.title),
           let pc = c.playcount { return (pc, c.loved) }
        guard let r = await lookup(artist: track.artist, title: track.title) else {
            if let c = FmCache.shared.get(artist: track.artist, title: track.title), let pc = c.playcount {
                return (pc, c.loved)
            }
            return nil
        }
        // queued scrobbles/loves aren't on the server yet: keep the local value if higher
        let local = FmCache.shared.get(artist: track.artist, title: track.title)
        let hasQueue = FmCache.shared.pendingCount() > 0
        // never lower a local playcount (historic data is precious)
        let pc = max(r.playcount, local?.playcount ?? 0)
        let loved = (hasQueue && local != nil) ? (local?.loved ?? r.loved) : r.loved
        FmCache.shared.set(artist: track.artist, title: track.title, playcount: pc, loved: loved)
        return (pc, loved)
    }

    /// raw GET /api/track, no cache side effects
    func lookup(artist: String, title: String) async -> (playcount: Int, loved: Bool)? {
        guard isEnabled, !artist.isEmpty, !title.isEmpty else { return nil }
        guard let (code, data) = await request("GET", "/api/track",
                                               query: ["artist": artist, "title": cleanQueryTitle(title)]),
              (200..<300).contains(code),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return ((obj["playcount"] as? Int) ?? 0, (obj["loved"] as? Bool) ?? false)
    }

    /// settings "Перевірити": nil = OK, else the reason
    func check() async -> String? {
        guard !Config.shared.fmToken.isEmpty else { return "не вказано токен" }
        guard let (code, _) = await request("GET", "/api/stats", timeout: 30) else {
            return "сервер недоступний"
        }
        if (200..<300).contains(code) { return nil }
        if code == 401 { return "токен не прийнято (401)" }
        return "помилка сервера (\(code))"
    }
}
