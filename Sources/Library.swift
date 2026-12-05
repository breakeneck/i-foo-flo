// Library — local + SFTP scanning. Remote tracks get metadata from the
// folder layout (tagging remote files would stream them whole).

import Foundation

struct Track: Codable {
    var url: URL            // local file or http://127.0.0.1 proxy URL
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval
    var remotePath: String? // sftp path when the source is the server
    var folder: String      // grouping header (album folder)
    var playcount: Int?     // FM server playcount, filled lazily
    var loved: Bool?        // FM server love state, filled lazily
    var lyrics: String?     // lyrics embedded in file tags (USLT/LYRICS)

    var isRemote: Bool { remotePath != nil }

    /// full path to the file — default sort key, shown in the Full Path column
    var fullPath: String {
        if let rp = remotePath { return rp }
        return url.path
    }

    /// directory containing the track — used by the folder tree
    var dirPath: String {
        if let rp = remotePath { return (rp as NSString).deletingLastPathComponent }
        return url.deletingLastPathComponent().path
    }
}

enum AudioExt {
    static let allowed = ["mp3", "m4a", "m4b", "aac", "alac", "flac", "wav", "aiff", "aif", "caf"]
}

// sftp://server/home/server/hdd/media/Music -> ("server", "/home/...")
func parseSftp(_ s: String) -> (host: String, path: String)? {
    guard s.hasPrefix("sftp://") else { return nil }
    let rest = String(s.dropFirst("sftp://".count))
    guard let slash = rest.firstIndex(of: "/") else { return nil }
    return (String(rest[..<slash]), String(rest[slash...]))
}

@MainActor
final class Library {
    private(set) var tracks: [Track] = []
    var onUpdated: (() -> Void)?
    private var scanSeq = 0

    var dirs: [String] { Config.shared.libraryDirs }

    func updateStats(at i: Int, playcount: Int?, loved: Bool?) {
        guard tracks.indices.contains(i) else { return }
        tracks[i].playcount = playcount
        tracks[i].loved = loved
    }

    func updateTags(at i: Int, artist: String, title: String, album: String, lyrics: String?) {
        tracks[i].artist = artist
        tracks[i].title = title
        tracks[i].album = album
        if let lyrics { tracks[i].lyrics = lyrics }
    }

    func hydrateStatsFromCache() {
        var map: [String: (Int, Bool)] = [:]
        for r in FmCache.shared.all() {
            let k = r.artist.lowercased() + "\u{1}" + cleanQueryTitle(r.title).lowercased()
            if let old = map[k] { map[k] = (max(old.0, r.playcount), old.1 || r.loved) }
            else { map[k] = (r.playcount, r.loved) }
        }
        guard !map.isEmpty else { return }
        for i in tracks.indices {
            guard let s = map[tracks[i].artist.lowercased() + "\u{1}" + cleanQueryTitle(tracks[i].title).lowercased()] else { continue }
            if tracks[i].playcount == nil { tracks[i].playcount = s.0 }
            if tracks[i].loved == nil { tracks[i].loved = s.1 }
        }
    }

    func scan() {
        scanSeq += 1
        let seq = scanSeq
        print("scan start, dirs: \(dirs)")
        // instant start: show last session's library while the real scan runs
        if tracks.isEmpty, let snap = loadSnapshot() {
            tracks = snap
            print("library snapshot: \(snap.count) tracks")
        }
        onUpdated?()
        Task {
            var result: [Track] = []
            for dir in dirs {
                if let r = parseSftp(dir) {
                    result.append(contentsOf: await scanRemote(host: r.host, root: r.path))
                } else {
                    result.append(contentsOf: await scanLocal(dir))
                }
            }
            guard seq == scanSeq else { return }
            // a failed scan (ssh down) must not wipe the snapshot we're showing
            if result.isEmpty && !tracks.isEmpty { print("scan empty, keeping snapshot"); return }
            let sorted = result.sorted {
                let c = $0.folder.localizedCaseInsensitiveCompare($1.folder)
                if c != .orderedSame { return c == .orderedAscending }
                return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }
            // nothing changed since the snapshot → no reload, no flicker
            func sig(_ t: Track) -> String {
                [t.fullPath, t.title, t.artist, t.album, String(Int(t.duration)), t.lyrics ?? ""].joined(separator: "\u{1}")
            }
            if sorted.count == tracks.count, Set(sorted.map(sig)) == Set(tracks.map(sig)) {
                print("scan: library unchanged")
                return
            }
            tracks = sorted
            onUpdated?()
            saveSnapshot()
        }
    }

    // MARK: library snapshot (instant startup)

    private struct Snapshot: Codable { var dirs: [String]; var tracks: [Track] }

    private var snapshotURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FooBarSwift/library.json")
    }

    private func loadSnapshot() -> [Track]? {
        guard let data = try? Data(contentsOf: snapshotURL),
              let snap = try? JSONDecoder().decode(Snapshot.self, from: data),
              snap.dirs == dirs, !snap.tracks.isEmpty else { return nil }
        // stats come from the FM cache, not from a stale snapshot
        return snap.tracks.map { var t = $0; t.playcount = nil; t.loved = nil; return t }
    }

    func saveSnapshot() {
        let snap = Snapshot(dirs: dirs, tracks: tracks)
        let url = snapshotURL
        DispatchQueue.global(qos: .utility).async {
            guard let data = try? JSONEncoder().encode(snap) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: folder rescan (tree context menu)

    /// rescan only `path` (a folder inside one of the library roots) and merge
    /// the fresh result back, replacing whatever we had under that folder
    func rescanFolder(path: String) {
        scanSeq += 1
        let seq = scanSeq
        print("rescan folder: \(path)")
        Task {
            var fresh: [Track] = []
            for dir in dirs {
                if let r = parseSftp(dir) {
                    if path == r.path || path.hasPrefix(r.path + "/") {
                        fresh = await scanRemote(host: r.host, root: r.path, sub: path)
                    } else if r.path.hasPrefix(path + "/") {
                        fresh.append(contentsOf: await scanRemote(host: r.host, root: r.path))
                    }
                } else {
                    let exp = (dir as NSString).expandingTildeInPath
                    if path == exp || path.hasPrefix(exp + "/") {
                        fresh = await scanLocal(path)
                    } else if exp.hasPrefix(path + "/") {
                        fresh.append(contentsOf: await scanLocal(exp))
                    }
                }
            }
            guard seq == scanSeq else { return }
            let prefix = path + "/"
            var kept = tracks.filter { !(($0.dirPath) == path || $0.dirPath.hasPrefix(prefix)) }
            kept.append(contentsOf: fresh)
            tracks = kept.sorted {
                let c = $0.folder.localizedCaseInsensitiveCompare($1.folder)
                if c != .orderedSame { return c == .orderedAscending }
                return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }
            hydrateStatsFromCache()
            print("rescan folder done: \(path), \(fresh.count) fresh tracks")
            saveSnapshot()
            onUpdated?()
        }
    }

    // MARK: local

    private func scanLocal(_ dir: String) async -> [Track] {
        let base = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        var files: [URL] = []
        if let en = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) {
            for case let url as URL in en where AudioExt.allowed.contains(url.pathExtension.lowercased()) {
                files.append(url)
            }
        }
        var outTracks: [Track] = []
        for url in files {
            let asset = AVURLAsset(url: url)
            var title = url.deletingPathExtension().lastPathComponent
            var artist = "", album = "", dur: TimeInterval = 0
            if let meta = try? await asset.load(.commonMetadata) {
                for item in meta {
                    guard let key = item.commonKey else { continue }
                    switch key {
                    case .commonKeyTitle:     title = item.stringValue ?? title
                    case .commonKeyArtist:    artist = item.stringValue ?? artist
                    case .commonKeyAlbumName: album = item.stringValue ?? album
                    default: break
                    }
                }
            }
            if let d = try? await asset.load(.duration), d.isNumeric { dur = CMTimeGetSeconds(d) }
                        let folder = !album.isEmpty ? cleanName(album)
                            : cleanName(url.deletingLastPathComponent().lastPathComponent)
                        outTracks.append(Track(url: url, title: title, artist: artist, album: album,
                                               duration: dur, remotePath: nil, folder: folder,
                                               playcount: nil, loved: nil, lyrics: nil))
        }
        return outTracks
    }

    // MARK: remote (ssh)

    /// One SSH call runs the bundled shared/scan.py on the server: it walks the tree,
    /// reads tags (server-side cache) and applies the path→artist/title/album/folder
    /// naming rules, printing one JSON object per line. Failure → [] (the caller keeps
    /// the snapshot).
    /// `sub`: scan only this folder inside `root` (folder rescan); artist / album
    /// are still derived from the path relative to the library root
    private func scanRemote(host: String, root: String, sub: String? = nil) async -> [Track] {
        guard let url = Bundle.main.url(forResource: "scan", withExtension: "py"),
              let script = try? String(contentsOf: url, encoding: .utf8) else {
            print("scan.py missing from app bundle Resources")
            return []
        }
        let args = sqt(root) + (sub.map { " " + sqt($0) } ?? "")
        let cmd = "python3 - \(args) <<'FBS_PY'\n\(script)\nFBS_PY"
        guard let out = try? await Ssh.run(host: host, command: cmd, timeout: 300) else {
            print("ssh scan FAILED host=\(host)")
            return []
        }
        var outTracks: [Track] = []
        for line in out.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let path = o["p"] as? String else { continue }
            // "lyrics" is present only when the file had a tag entry (old: tags[path] != nil)
            outTracks.append(Track(url: URL(string: "about:blank")!,
                                   title: o["title"] as? String ?? "",
                                   artist: o["artist"] as? String ?? "",
                                   album: o["album"] as? String ?? "",
                                   duration: TimeInterval(o["duration"] as? Int ?? 0),
                                   remotePath: path,
                                   folder: o["folder"] as? String ?? "",
                                   playcount: nil, loved: nil,
                                   lyrics: o["lyrics"] as? String))
        }
        print("ssh scan ok: \(outTracks.count) tracks")
        return outTracks
    }
}

/// strip "01 - " track prefixes and trailing "(2000)" years from display names
func cleanName(_ s: String) -> String {
    var t = s
    if let r = t.range(of: #"^\d{1,4}\s*-\s*"#, options: .regularExpression) { t.removeSubrange(r) }
    if let r = t.range(of: #"\s*\(\d{4}\)\s*$"#, options: .regularExpression) { t.removeSubrange(r) }
    return t.trimmingCharacters(in: .whitespaces)
}

func sqt(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

import AVFoundation