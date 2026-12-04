// Last.fm — API v2 with api_sig signing (same key the Python app uses).
// Scrobbles, now-playing, love/unlove, per-track playcount.

import Foundation

// strip '01. ' / '07 - ' track-number prefixes and trailing '(1999)' year —
// Last.fm and lyrics sites don't index those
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
final class LastFM {
    static let shared = LastFM()

    // built-in key (inherited from the Python app); the user can set their own
    static let builtinKey = "ad6ab7666c6d445fd6a65957d4ff823e"
    static let builtinSecret = "c0b02d43ce286b7da4d54138bd0f75c0"
    private var apiKey: String { Config.shared.lastfmApiKey.isEmpty ? Self.builtinKey : Config.shared.lastfmApiKey }
    private var apiSecret: String {
        Config.shared.lastfmApiKey.isEmpty ? Self.builtinSecret : Config.shared.lastfmApiSecret
    }

    /// last API error (code, message) — e.g. 6 "Track not found", 33 "Pro Required"
    private(set) var lastError: (code: Int, message: String)?
    /// set when the API KEY itself is refused (invalid / suspended / Pro-only /
    /// rate-limited): every call will fail, so callers must stop, not mark tracks
    private(set) var keyProblem: String?
    static let keyErrorCodes: Set<Int> = [10, 26, 29, 33]
    private let base = "https://ws.audioscrobbler.com/2.0/"
    private var sessionKey: String?
    private(set) var authFailed = false
    /// at least one API call went through since launch / the last reset
    private(set) var everOK = false
    /// key / login verdict changed (status pill)
    var onStatus: (() -> Void)?

    var isEnabled: Bool {
        Config.shared.lastfmEnabled && !Config.shared.lastfmUser.isEmpty
            && !Config.shared.lastfmPassword.isEmpty
    }

    private func signed(_ params: [String: String], write: Bool) -> [String: String] {
        var p = params
        p["api_key"] = apiKey
        if write, let sk = sessionKey { p["sk"] = sk }
        let sig = p.keys.sorted().map { $0 + (p[$0] ?? "") }.joined() + apiSecret
        p["api_sig"] = sig.md5hex
        p["format"] = "json"
        return p
    }

    @discardableResult
    func login() async -> Bool {
        guard isEnabled else { return false }
        if sessionKey != nil { return true }
        let user = Config.shared.lastfmUser
        let pass = Config.shared.lastfmPassword
        // mobile session: authToken = md5(username + md5(password)) (current Last.fm scheme)
        var p = ["method": "auth.getMobileSession", "username": user,
                 "authToken": (user + pass.md5hex).md5hex]
        p["api_key"] = apiKey
        let sig = p.keys.sorted().map { $0 + p[$0]! }.joined() + apiSecret
        p["api_sig"] = sig.md5hex
        p["format"] = "json"
        guard let obj = await request(method: "POST", params: p),
              let key = obj.pathAny("session", "key") as? String else {
            print("fm login FAILED")
            if !authFailed { authFailed = true; onStatus?() }
            return false
        }
        sessionKey = key
        if authFailed { authFailed = false; onStatus?() }
        return true
    }

    func updateNowPlaying(artist: String, title: String) {
        guard isEnabled else { return }
        Task {
            await login()
            _ = await request(method: "POST", params: signed(
                ["method": "track.updateNowPlaying", "artist": artist, "track": cleanQueryTitle(title)],
                write: true))
        }
    }

    func scrobble(artist: String, title: String, album: String, start: Date) {
        guard isEnabled else { return }
        Task {
            await login()
            _ = await request(method: "POST", params: signed([
                "method": "track.scrobble", "artist": artist, "track": cleanQueryTitle(title),
                "album": album, "timestamp": String(Int(start.timeIntervalSince1970)),
            ], write: true))
        }
    }

    func setLoved(_ track: Track, loved: Bool, completion: @escaping @MainActor (Bool) -> Void) {
        guard isEnabled else { completion(false); return }
        Task { @MainActor in
            await login()
            let ok = await request(method: "POST", params: signed([
                "method": loved ? "track.love" : "track.unlove",
                "artist": track.artist, "track": cleanQueryTitle(track.title),
            ], write: true)) != nil
            if ok { FmCache.shared.set(artist: track.artist, title: track.title,
                                       playcount: nil, loved: loved) }
            completion(ok)
        }
    }

    // playcount + loved state for one track
    func info(for track: Track, force: Bool = false) async -> (playcount: Int, loved: Bool)? {
        guard isEnabled else { return nil }
        if !force, let c = FmCache.shared.get(artist: track.artist, title: track.title),
           let pc = c.playcount {
            return (pc, c.loved)
        }
        await login()
        lastError = nil
        guard let obj = await request(method: "GET", params: signed([
            "method": "track.getInfo", "artist": track.artist, "track": cleanQueryTitle(track.title),
            "username": Config.shared.lastfmUser,
        ], write: false)) else {
            // API said no such track (error 6) → remember, don't retry weekly;
            // a plain network failure is retried next pass
            print("fm getInfo fail: \(track.artist) / \(track.title) err=\(lastError?.code ?? 0)")
            if lastError?.code == 6 { FmCache.shared.markUnknown(artist: track.artist, title: track.title) }
            return nil
        }
        guard let info = obj.pathAny("track") as? [String: Any] else {
            FmCache.shared.markUnknown(artist: track.artist, title: track.title)
            return nil
        }
        let pc = Int(info["userplaycount"] as? String ?? "") ?? 0
        let loved = (info["userloved"] as? String) == "1"
        FmCache.shared.set(artist: track.artist, title: track.title,
                           playcount: pc, loved: loved)
        return (pc, loved)
    }

    struct Match { var artist: String; var title: String; var playcount: Int; var loved: Bool }

    /// raw track.getInfo for an exact artist/title (no cache, no side effects)
    func lookup(artist: String, title: String) async -> Match? {
        guard isEnabled, !artist.isEmpty, !title.isEmpty else { return nil }
        guard let obj = await request(method: "GET", params: signed([
            "method": "track.getInfo", "artist": artist, "track": title,
            "username": Config.shared.lastfmUser,
        ], write: false)), let info = obj.pathAny("track") as? [String: Any] else { return nil }
        return Match(artist: (info["artist"] as? [String: Any])?["name"] as? String ?? artist,
                     title: info["name"] as? String ?? title,
                     playcount: Int(info["userplaycount"] as? String ?? "") ?? 0,
                     loved: (info["userloved"] as? String) == "1")
    }

    /// Find where the user's scrobbles for this track actually live:
    /// as tagged → artist/title swapped → Last.fm's own search (fixes missing
    /// diacritics, "feat." noise…). Returns (as-tagged, best alternative if better).
    func bestMatch(artist: String, title: String) async -> (exact: Match?, better: Match?) {
        let q = cleanQueryTitle(title)
        lastError = nil
        let exact = await lookup(artist: artist, title: q)
        if exact == nil, keyProblem != nil { return (nil, nil) }   // key refused: don't keep trying
        var best = exact
        func consider(_ m: Match?) {
            guard let m else { return }
            if m.playcount > (best?.playcount ?? 0) || (best == nil) { best = m }
        }
        if (exact?.playcount ?? 0) < 5 {
            consider(await lookup(artist: q, title: artist))
        }
        if (best?.playcount ?? 0) == 0,
           let obj = await request(method: "GET", params: signed([
               "method": "track.search", "track": "\(artist) \(q)", "limit": "3",
           ], write: false)),
           let list = obj.pathAny("results", "trackmatches", "track") as? [[String: Any]] {
            for t in list.prefix(3) {
                guard let a = t["artist"] as? String, let n = t["name"] as? String else { continue }
                consider(await lookup(artist: a, title: n))
            }
        }
        let better: Match?
        if let b = best, let e = exact {
            better = (b.artist != e.artist || b.title != e.title) && b.playcount > e.playcount ? b : nil
        } else {
            better = exact == nil ? best : nil
        }
        if let e = exact {
            FmCache.shared.set(artist: artist, title: title, playcount: e.playcount, loved: e.loved)
        }
        return (exact, better)
    }

    // all loved tracks (paginated) -> local cache
    func importLoved() async -> Int {
        guard await login() else { return 0 }
        var pairs: [(String, String)] = []
        var page = 1
        while page <= 40 {   // 50 per page, 2000 cap
            guard let obj = await request(method: "GET", params: signed([
                "method": "user.getLovedTracks", "username": Config.shared.lastfmUser,
                "limit": "50", "page": String(page),
            ], write: false)),
            let tracks = obj.pathAny("lovedtracks", "track") as? [[String: Any]],
            !tracks.isEmpty else { break }
            for t in tracks {
                let a = t["artist"] as? [String: Any]
                if let artist = a?["name"] as? String, let title = t["name"] as? String {
                    pairs.append((artist, title))
                }
            }
            let total = Int(obj.pathAny("lovedtracks", "@attr", "total") as? String ?? "")
                ?? Int(obj.pathAny("lovedtracks", "@total") as? String ?? "") ?? 0
            if pairs.count >= total || tracks.count < 50 { break }
            page += 1
        }
        FmCache.shared.importLoved(pairs)
        print("fm loved import: \(pairs.count) tracks")
        return pairs.count
    }

    private func request(method: String, params: [String: String]) async -> [String: Any]? {
        guard var comps = URLComponents(string: base) else { return nil }
        comps.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if method == "POST" {
            // params already in URL for sig simplicity; Last.fm accepts query-signed POST
            req.httpBody = Data()
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              resp is HTTPURLResponse,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        // Last.fm sends API errors (e.g. 6 "Track not found") with HTTP 404 —
        // still a valid answer, not a network failure
        if obj["error"] != nil {
            let code = (obj["error"] as? Int) ?? Int("\(obj["error"]!)") ?? 0
            let msg = obj["message"] as? String ?? ""
            lastError = (code, msg)
            if Self.keyErrorCodes.contains(code) {
                let was = keyProblem
                keyProblem = "Last.fm відмовляє API-ключу (помилка \(code): \(msg))"
                if was == nil { onStatus?() }
            }
            print("fm api error \(obj["error"] ?? "?"): \(obj["message"] ?? "") [\(params["method"] ?? "")]")
            return nil
        }
        let changed = keyProblem != nil || !everOK
        keyProblem = nil
        everOK = true
        if changed { onStatus?() }
        return obj
    }

    /// one cheap read call to verify the API key works; nil = OK, else why not
    func checkKey() async -> String? {
        keyProblem = nil
        lastError = nil
        let obj = await request(method: "GET", params: signed([
            "method": "user.getInfo", "user": Config.shared.lastfmUser], write: false))
        if obj != nil { return nil }
        return keyProblem ?? lastError.map { "Last.fm помилка \($0.code): \($0.message)" } ?? "немає зв'язку з Last.fm"
    }

    /// forget a cached session/key verdict after the key was changed in settings
    func resetAuth() { sessionKey = nil; authFailed = false; keyProblem = nil; everOK = false; onStatus?() }
}

extension Dictionary {
    fileprivate func pathAny(_ keys: String...) -> Any? {
        var cur: Any? = self
        for k in keys {
            guard let d = cur as? [String: Any] else { return nil }
            cur = d[k]
        }
        return cur
    }
}