// Tag editor (⌘E / F2 / context menu) — MP3 (ID3v2.3) and FLAC (Vorbis comments).
// Local files: written natively. Remote files: read/rewritten server-side via
// ssh + python3 + mutagen. Writers MERGE: only the fields shown in the editor
// are replaced; cover art (APIC/PICTURE) and every other frame/comment is kept.

import AppKit

struct TagValues {
    var artist = "", title = "", album = "", year = ""
    var genre = "", trackNo = "", durationMs = "", lyrics = ""

    var json: String {
        let d: [String: String] = ["artist": artist, "title": title, "album": album,
                                   "year": year, "genre": genre, "track": trackNo,
                                   "duration": durationMs, "lyrics": lyrics]
        let j = try! JSONSerialization.data(withJSONObject: d)
        return String(decoding: j, as: UTF8.self)
    }

    init() {}

    init(json obj: [String: Any]) {
        func s(_ k: String) -> String {
            (obj[k] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        artist = s("artist"); title = s("title"); album = s("album"); year = s("year")
        genre = s("genre"); trackNo = s("track"); durationMs = s("duration")
        lyrics = obj["lyrics"] as? String ?? ""
    }
}

enum TagWriterError: LocalizedError {
    case notAudio(String), corrupted(String)
    var errorDescription: String? {
        switch self { case .notAudio(let m), .corrupted(let m): return m }
    }
}

enum TagWriter {
    // MARK: - ID3 helpers

    /// frames we own; everything else (APIC cover, TPE2, COMM, TXXX…) is preserved
    private static let managedID3: Set<String> = ["TIT2", "TPE1", "TALB", "TYER", "TDRC",
                                                   "TCON", "TRCK", "TLEN", "USLT"]

    // text encoding: UTF-16 with BOM (universal for ID3v2.3 readers)
    private static func u16(_ s: String) -> [UInt8] {
        var d: [UInt8] = [0xFF, 0xFE]
        for unit in s.utf16 { d.append(UInt8(unit & 0xFF)); d.append(UInt8(unit >> 8)) }
        return d
    }

    private static func be32(_ n: Int) -> [UInt8] {
        [UInt8(n >> 24 & 0xFF), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)]
    }

    private static func synchsafe(_ n: Int) -> [UInt8] {
        [UInt8((n >> 21) & 0x7F), UInt8((n >> 14) & 0x7F), UInt8((n >> 7) & 0x7F), UInt8(n & 0x7F)]
    }

    private static func frame(_ id: String, _ body: [UInt8]) -> [UInt8] {
        Array(id.utf8) + be32(body.count) + [0, 0] + body
    }

    struct ID3Parsed {
        var frames: [(id: String, body: [UInt8])] = []
        var audioStart = 0
    }

    /// parse an ID3v2.3/2.4 tag at the start of the file (v2.2 → no frames, just skipped)
    static func parseID3(_ b: [UInt8]) -> ID3Parsed {
        var out = ID3Parsed()
        guard b.count > 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 else { return out }
        let ver = Int(b[3]), flags = b[5]
        let size = Int(b[6]) << 21 | Int(b[7]) << 14 | Int(b[8]) << 7 | Int(b[9])
        let end = min(10 + size + ((flags & 0x10) != 0 ? 10 : 0), b.count)
        out.audioStart = end
        guard ver == 3 || ver == 4 else { return out }
        var p = 10
        if flags & 0x40 != 0, p + 4 <= end {   // extended header
            let eh = ver == 4
                ? (Int(b[p]) << 21 | Int(b[p+1]) << 14 | Int(b[p+2]) << 7 | Int(b[p+3]))
                : (Int(b[p]) << 24 | Int(b[p+1]) << 16 | Int(b[p+2]) << 8 | Int(b[p+3])) + 4
            p += eh
        }
        while p + 10 <= end, b[p] != 0 {
            let id = String(decoding: b[p..<p+4], as: UTF8.self)
            let sz = ver == 4
                ? (Int(b[p+4]) << 21 | Int(b[p+5]) << 14 | Int(b[p+6]) << 7 | Int(b[p+7]))
                : (Int(b[p+4]) << 24 | Int(b[p+5]) << 16 | Int(b[p+6]) << 8 | Int(b[p+7]))
            guard sz > 0, p + 10 + sz <= end else { break }
            out.frames.append((id, Array(b[p+10..<p+10+sz])))
            p += 10 + sz
        }
        return out
    }

    private static func decodeText(_ body: [UInt8]) -> String {
        guard let enc = body.first else { return "" }
        let rest = Data(body.dropFirst())
        let s: String
        switch enc {
        case 0: s = String(data: rest, encoding: .isoLatin1) ?? ""
        case 1: s = String(data: rest, encoding: .utf16) ?? ""
        case 2: s = String(data: rest, encoding: .utf16BigEndian) ?? ""
        default: s = String(decoding: rest, as: UTF8.self)
        }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespacesAndNewlines))
    }

    private static func decodeUSLT(_ body: [UInt8]) -> String {
        guard body.count > 4 else { return "" }
        let enc = body[0]
        let rest = Array(body[4...])   // skip enc + lang
        var i = 0
        if enc == 1 || enc == 2 {
            while i + 1 < rest.count, !(rest[i] == 0 && rest[i+1] == 0) { i += 2 }
            i += 2
        } else {
            while i < rest.count, rest[i] != 0 { i += 1 }
            i += 1
        }
        guard i <= rest.count else { return "" }
        return decodeText([enc] + rest[i...])
    }

    // MARK: - read (prefill the editor with what's really in the file)

    static func readLocal(url: URL) throws -> TagValues {
        let b = [UInt8](try Data(contentsOf: url))
        if url.pathExtension.lowercased() == "flac" {
            let c = try flacComments(b).comments
            func g(_ k: String) -> String {
                c.first { $0.uppercased().hasPrefix(k + "=") }.map { String($0.dropFirst(k.count + 1)) } ?? ""
            }
            var v = TagValues()
            v.artist = g("ARTIST"); v.title = g("TITLE"); v.album = g("ALBUM"); v.year = g("DATE")
            v.genre = g("GENRE"); v.trackNo = g("TRACKNUMBER"); v.durationMs = g("LENGTH")
            v.lyrics = g("LYRICS").isEmpty ? g("UNSYNCEDLYRICS") : g("LYRICS")
            return v
        }
        var v = TagValues()
        for f in parseID3(b).frames {
            switch f.id {
            case "TPE1": v.artist = decodeText(f.body)
            case "TIT2": v.title = decodeText(f.body)
            case "TALB": v.album = decodeText(f.body)
            case "TYER", "TDRC": if v.year.isEmpty { v.year = decodeText(f.body) }
            case "TCON": v.genre = decodeText(f.body)
            case "TRCK": v.trackNo = decodeText(f.body)
            case "TLEN": v.durationMs = decodeText(f.body)
            case "USLT": if v.lyrics.isEmpty { v.lyrics = decodeUSLT(f.body) }
            default: break
            }
        }
        return v
    }

    static func readRemote(host: String, path: String) async throws -> TagValues {
        let out = try await runPy(host: host, script: pyReadScript, path: path, values: nil)
        guard let line = out.split(separator: "\n").last,
              let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        else { throw TagWriterError.corrupted("не вдалося прочитати теги: \(out.prefix(200))") }
        return TagValues(json: obj)
    }

    // MARK: - write local MP3

    static func buildTag(_ v: TagValues, keep: [(id: String, body: [UInt8])]) -> [UInt8] {
        var frames: [UInt8] = []
        for (id, val) in [("TIT2", v.title), ("TPE1", v.artist), ("TALB", v.album),
                          ("TYER", v.year), ("TCON", v.genre), ("TRCK", v.trackNo),
                          ("TLEN", v.durationMs)] where !val.isEmpty {
            frames += frame(id, [0x01] + u16(val))
        }
        if !v.lyrics.isEmpty {
            frames += frame("USLT", [0x01] + Array("eng".utf8) + u16("") + [0, 0] + u16(v.lyrics))
        }
        for f in keep where !managedID3.contains(f.id) { frames += frame(f.id, f.body) }
        frames += [UInt8](repeating: 0, count: 1024)   // padding: cheap future rewrites
        return Array("ID3".utf8) + [3, 0, 0] + synchsafe(frames.count) + frames
    }

    static func writeLocal(url: URL, values: TagValues) throws {
        if url.pathExtension.lowercased() == "flac" { try writeLocalFlac(url: url, values: values); return }
        let raw = [UInt8](try Data(contentsOf: url))
        let parsed = parseID3(raw)
        var audio = Array(raw[parsed.audioStart...])
        if audio.count > 128, audio[audio.count - 128] == 0x54, audio[audio.count - 127] == 0x41,
           audio[audio.count - 126] == 0x47 {   // ID3v1 "TAG" trailer
            audio.removeLast(128)
        }
        try replaceAtomically(url, with: Data(buildTag(values, keep: parsed.frames) + audio))
    }

    private static func replaceAtomically(_ url: URL, with data: Data) throws {
        let tmp = url.appendingPathExtension("amltmp")
        try data.write(to: tmp)
        do { _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp) }
        catch { try? FileManager.default.removeItem(at: tmp); throw error }
    }

    // MARK: - FLAC

    private struct FlacBlock { var type: UInt8; var payload: [UInt8] }

    private static func flacBlocks(_ raw: [UInt8]) throws -> (blocks: [FlacBlock], audioStart: Int) {
        guard raw.count > 4, raw[0...3] == [0x66, 0x4C, 0x61, 0x43] else {
            throw TagWriterError.notAudio("не FLAC (немає магії fLaC)")
        }
        var blocks: [FlacBlock] = []
        var off = 4
        while true {
            guard off + 4 <= raw.count else { throw TagWriterError.corrupted("обрізаний заголовок") }
            let hdr = raw[off]
            let size = Int(raw[off + 1]) << 16 | Int(raw[off + 2]) << 8 | Int(raw[off + 3])
            guard off + 4 + size <= raw.count else { throw TagWriterError.corrupted("обрізаний блок") }
            blocks.append(FlacBlock(type: hdr & 0x7f, payload: Array(raw[off + 4 ..< off + 4 + size])))
            off += 4 + size
            if hdr & 0x80 != 0 { break }
        }
        return (blocks, off)
    }

    private static func le32(_ b: [UInt8], _ p: Int) -> Int {
        Int(b[p]) | Int(b[p+1]) << 8 | Int(b[p+2]) << 16 | Int(b[p+3]) << 24
    }

    private static func flacComments(_ raw: [UInt8]) throws -> (vendor: [UInt8], comments: [String]) {
        guard let vc = try flacBlocks(raw).blocks.first(where: { $0.type == 4 })?.payload,
              vc.count >= 8 else { return (Array("foobar-swift".utf8), []) }
        var p = 0
        let vl = le32(vc, p); p += 4
        guard p + vl + 4 <= vc.count else { return (Array("foobar-swift".utf8), []) }
        let vendor = Array(vc[p..<p+vl]); p += vl
        let n = le32(vc, p); p += 4
        var out: [String] = []
        for _ in 0..<n {
            guard p + 4 <= vc.count else { break }
            let l = le32(vc, p); p += 4
            guard p + l <= vc.count else { break }
            out.append(String(decoding: vc[p..<p+l], as: UTF8.self)); p += l
        }
        return (vendor, out)
    }

    // rewrite the VORBIS_COMMENT block, keeping all other blocks (STREAMINFO,
    // PICTURE, PADDING…) and all unmanaged comments byte-identical
    static func writeLocalFlac(url: URL, values: TagValues) throws {
        let raw = [UInt8](try Data(contentsOf: url))
        let (vendor, old) = try flacComments(raw)
        let managed: Set<String> = ["ARTIST", "TITLE", "ALBUM", "DATE", "GENRE", "TRACKNUMBER",
                                    "LENGTH", "LYRICS", "UNSYNCEDLYRICS"]
        var comments = old.filter { c in
            guard let eq = c.firstIndex(of: "=") else { return true }
            return !managed.contains(c[..<eq].uppercased())
        }
        func add(_ key: String, _ v: String) {
            let s = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { comments.append("\(key)=\(s)") }
        }
        add("ARTIST", values.artist); add("TITLE", values.title); add("ALBUM", values.album)
        add("DATE", values.year); add("GENRE", values.genre); add("TRACKNUMBER", values.trackNo)
        add("LENGTH", values.durationMs); add("LYRICS", values.lyrics)
        try writeFlacComments(url: url, raw: raw, vendor: vendor, comments: comments)
    }

    static func writeFlacComments(url: URL, raw: [UInt8], vendor: [UInt8], comments: [String]) throws {
        let (blocks, audioStart) = try flacBlocks(raw)
        func le(_ n: Int) -> [UInt8] { [UInt8(n & 0xff), UInt8(n >> 8 & 0xff), UInt8(n >> 16 & 0xff), UInt8(n >> 24 & 0xff)] }
        var vc = le(vendor.count) + vendor + le(comments.count)
        for c in comments { let cd = Array(c.utf8); vc += le(cd.count) + cd }
        // STREAMINFO must stay block 0; fresh VORBIS_COMMENT right after it
        var newBlocks: [FlacBlock] = []
        for b in blocks where b.type != 4 {
            newBlocks.append(b)
            if b.type == 0 { newBlocks.append(FlacBlock(type: 4, payload: vc)) }
        }
        if !newBlocks.contains(where: { $0.type == 4 }) {
            newBlocks.insert(FlacBlock(type: 4, payload: vc), at: min(1, newBlocks.count))
        }
        var out = Array("fLaC".utf8)
        for (i, b) in newBlocks.enumerated() {
            out.append(b.type | (i == newBlocks.count - 1 ? 0x80 : 0))
            let s = b.payload.count
            out += [UInt8(s >> 16 & 0xff), UInt8(s >> 8 & 0xff), UInt8(s & 0xff)]
            out += b.payload
        }
        out += raw[audioStart...]
        try replaceAtomically(url, with: Data(out))
    }

    // MARK: - remote (ssh + python3 + mutagen)

    static let pyReadScript = """
        import json, sys
        p = sys.argv[1]
        if p.lower().endswith('.flac'):
            from mutagen.flac import FLAC
            t = FLAC(p).tags or {}
            def g(k):
                v = t.get(k)
                return v[0] if v else ''
            out = dict(artist=g('ARTIST'), title=g('TITLE'), album=g('ALBUM'), year=g('DATE'),
                       genre=g('GENRE'), track=g('TRACKNUMBER'), duration=g('LENGTH'),
                       lyrics=g('LYRICS') or g('UNSYNCEDLYRICS'))
        else:
            from mutagen.id3 import ID3, ID3NoHeaderError
            try:
                t = ID3(p)
            except ID3NoHeaderError:
                t = None
            def g(fid):
                if t is None: return ''
                f = t.get(fid)
                return str(f.text[0]) if f is not None and f.text else ''
            lyr = ''
            if t is not None:
                us = t.getall('USLT')
                lyr = us[0].text if us else ''
            out = dict(artist=g('TPE1'), title=g('TIT2'), album=g('TALB'),
                       year=g('TDRC') or g('TYER'), genre=g('TCON'), track=g('TRCK'),
                       duration=g('TLEN'), lyrics=lyr)
        print(json.dumps(out, ensure_ascii=False))
        """

    static let pyWriteScript = """
        import base64, json, sys
        p = sys.argv[1]
        vals = json.loads(base64.b64decode(sys.argv[2]).decode())
        def v(k): return (vals.get(k) or '').strip()
        if p.lower().endswith('.flac'):
            from mutagen.flac import FLAC
            audio = FLAC(p)
            if audio.tags is None: audio.add_tags()
            tags = audio.tags
            if 'UNSYNCEDLYRICS' in tags: del tags['UNSYNCEDLYRICS']
            for key, field in [('ARTIST','artist'),('TITLE','title'),('ALBUM','album'),
                               ('DATE','year'),('GENRE','genre'),('TRACKNUMBER','track'),
                               ('LENGTH','duration'),('LYRICS','lyrics')]:
                if v(field): tags[key] = [v(field)]
                elif key in tags: del tags[key]
            audio.save()
        else:
            from mutagen.id3 import ID3, ID3NoHeaderError, TIT2, TPE1, TALB, TDRC, TCON, TRCK, TLEN, USLT
            try:
                t = ID3(p)
            except ID3NoHeaderError:
                t = ID3()
            for cls, fid, key in [(TIT2,'TIT2','title'),(TPE1,'TPE1','artist'),(TALB,'TALB','album'),
                                  (TDRC,'TDRC','year'),(TCON,'TCON','genre'),(TRCK,'TRCK','track'),
                                  (TLEN,'TLEN','duration')]:
                t.delall(fid)
                if fid == 'TDRC': t.delall('TYER')
                if v(key): t.add(cls(encoding=1, text=[v(key)]))
            t.delall('USLT')
            if v('lyrics'): t.add(USLT(encoding=1, lang='eng', desc='', text=vals['lyrics']))
            t.save(p, v2_version=3)
        print('ok')
        """

    private static func runPy(host: String, script: String, path: String, values: TagValues?) async throws -> String {
        try await runPy(host: host, script: script, path: path, arg: values?.json)
    }

    private static func runPy(host: String, script: String, path: String, arg: String?) async throws -> String {
        let b64 = Data(script.utf8).base64EncodedString()
        let vals = arg.map { " " + Data($0.utf8).base64EncodedString() } ?? ""
        // unique temp file per call: concurrent read+write must not clobber each other
        let tmp = "/tmp/fbs_tag_\(UUID().uuidString.prefix(8)).py"
        return try await Ssh.run(host: host,
            command: "echo \(b64) | base64 -d > \(tmp) && python3 \(tmp) \(sqt(path))\(vals); rc=$?; rm -f \(tmp); exit $rc",
            timeout: 60)
    }

    static func writeRemote(host: String, path: String, values: TagValues) async throws {
        let out = try await runPy(host: host, script: pyWriteScript, path: path, values: values)
        guard out.contains("ok") else { throw TagWriterError.corrupted("сервер не підтвердив запис") }
    }
}

// MARK: - AI notes stored in the file's tags
// MP3: ID3 TXXX frames (description = key); FLAC: Vorbis comments.
// Keys: INTERPRETATION, TRANSLATION, AI_CHAT, WORD_TRANSLATIONS. Other formats aren't written
// (the local DB still has them).

extension TagWriter {
    static let aiKeys = ["INTERPRETATION", "TRANSLATION", "AI_CHAT", "WORD_TRANSLATIONS"]

    static func supportsAINotes(_ path: String) -> Bool {
        ["mp3", "flac"].contains((path as NSString).pathExtension.lowercased())
    }

    private static func txxx(_ body: [UInt8]) -> (desc: String, value: String)? {
        guard let enc = body.first else { return nil }
        let rest = Array(body.dropFirst())
        var i = 0
        if enc == 1 || enc == 2 {
            while i + 1 < rest.count, !(rest[i] == 0 && rest[i+1] == 0) { i += 2 }
            let desc = decodeText([enc] + rest[0..<min(i, rest.count)])
            i += 2
            return (desc, i <= rest.count ? decodeText([enc] + rest[i...]) : "")
        }
        while i < rest.count, rest[i] != 0 { i += 1 }
        let desc = decodeText([enc] + rest[0..<i])
        i += 1
        return (desc, i <= rest.count ? decodeText([enc] + rest[i...]) : "")
    }

    /// key → text for every AI note present in the file
    static func readAINotesLocal(url: URL) throws -> [String: String] {
        let b = [UInt8](try Data(contentsOf: url))
        var out: [String: String] = [:]
        if url.pathExtension.lowercased() == "flac" {
            for c in try flacComments(b).comments {
                guard let eq = c.firstIndex(of: "=") else { continue }
                let k = c[..<eq].uppercased()
                if aiKeys.contains(k) { out[k] = String(c[c.index(after: eq)...]) }
            }
            return out
        }
        for f in parseID3(b).frames where f.id == "TXXX" {
            if let t = txxx(f.body), aiKeys.contains(t.desc.uppercased()) { out[t.desc.uppercased()] = t.value }
        }
        return out
    }

    /// set/replace only the given keys ("" removes one); everything else stays
    static func writeAINotesLocal(url: URL, notes: [String: String]) throws {
        let raw = [UInt8](try Data(contentsOf: url))
        let keys = Set(notes.keys)
        if url.pathExtension.lowercased() == "flac" {
            let (vendor, old) = try flacComments(raw)
            var comments = old.filter { c in
                guard let eq = c.firstIndex(of: "=") else { return true }
                return !keys.contains(c[..<eq].uppercased())
            }
            for (k, v) in notes.sorted(by: { $0.key < $1.key }) where !v.isEmpty { comments.append("\(k)=\(v)") }
            try writeFlacComments(url: url, raw: raw, vendor: vendor, comments: comments)
            return
        }
        let parsed = parseID3(raw)
        var frames: [UInt8] = []
        for f in parsed.frames {
            if f.id == "TXXX", let t = txxx(f.body), keys.contains(t.desc.uppercased()) { continue }
            frames += frame(f.id, f.body)
        }
        for (k, v) in notes.sorted(by: { $0.key < $1.key }) where !v.isEmpty {
            frames += frame("TXXX", [0x01] + u16(k) + [0, 0] + u16(v))
        }
        frames += [UInt8](repeating: 0, count: 1024)
        var audio = Array(raw[parsed.audioStart...])
        // ID3v1 trailer is dropped exactly like the editor does (v2 carries the data)
        if audio.count > 128, audio[audio.count - 128] == 0x54, audio[audio.count - 127] == 0x41,
           audio[audio.count - 126] == 0x47 { audio.removeLast(128) }
        let tag = Array("ID3".utf8) + [3, 0, 0] + synchsafe(frames.count) + frames
        try replaceAtomically(url, with: Data(tag + audio))
    }

    static let pyNotesScript = """
        import base64, json, sys
        p = sys.argv[1]
        write = len(sys.argv) > 2
        notes = json.loads(base64.b64decode(sys.argv[2]).decode()) if write else {}
        KEYS = ['INTERPRETATION', 'TRANSLATION', 'AI_CHAT', 'WORD_TRANSLATIONS']
        if p.lower().endswith('.flac'):
            from mutagen.flac import FLAC
            audio = FLAC(p)
            if not write:
                t = audio.tags or {}
                print(json.dumps({k: t.get(k)[0] for k in KEYS if t.get(k)}, ensure_ascii=False)); sys.exit(0)
            if audio.tags is None: audio.add_tags()
            for k, v in notes.items():
                if k in audio.tags: del audio.tags[k]
                if v: audio.tags[k] = [v]
            audio.save()
        else:
            from mutagen.id3 import ID3, ID3NoHeaderError, TXXX
            try:
                t = ID3(p)
            except ID3NoHeaderError:
                if not write:
                    print('{}'); sys.exit(0)
                t = ID3()
            if not write:
                out = {}
                for k in KEYS:
                    f = t.get('TXXX:' + k)
                    if f is not None and f.text: out[k] = str(f.text[0])
                print(json.dumps(out, ensure_ascii=False)); sys.exit(0)
            for k, v in notes.items():
                t.delall('TXXX:' + k)
                if v: t.add(TXXX(encoding=1, desc=k, text=[v]))
            if t.version < (2, 4, 0):
                t.update_to_v23(); t.save(p, v2_version=3)
            else:
                t.save(p)
        print('ok')
        """

    static func readAINotesRemote(host: String, path: String) async throws -> [String: String] {
        let out = try await runPy(host: host, script: pyNotesScript, path: path, arg: nil)
        guard let line = out.split(separator: "\n").last,
              let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        else { throw TagWriterError.corrupted("не вдалося прочитати AI-теги: \(out.prefix(200))") }
        return obj.compactMapValues { $0 as? String }
    }

    static func writeAINotesRemote(host: String, path: String, notes: [String: String]) async throws {
        let j = try JSONSerialization.data(withJSONObject: notes)
        let out = try await runPy(host: host, script: pyNotesScript, path: path,
                                  arg: String(decoding: j, as: UTF8.self))
        guard out.contains("ok") else { throw TagWriterError.corrupted("сервер не підтвердив запис") }
    }
}

@MainActor
final class TagEditorWindow: NSObject, NSWindowDelegate {
    static let shared = TagEditorWindow()
    private var window: NSWindow?
    private var fields: [String: NSTextField] = [:]
    private var pathField: NSTextField?
    private var lyricsView: NSTextView?
    private var statusLabel: NSTextField?
    private var saveButton: NSButton?
    private var fmLabel: NSTextField?
    private var fmLoveButton: NSButton?
    private var fmReadButton: NSButton?
    private var fmApplyButton: NSButton?
    private var fmSuggestion: LastFM.Match?
    private var fmLoved = false
    private var currentTrack: Track?
    private var loadSeq = 0

    func edit(track: Track) {
        if window == nil { build() }
        currentTrack = track
        loadSeq += 1
        let seq = loadSeq
        // instant prefill from what the library knows; real tags replace it below
        var v = TagValues()
        v.artist = track.artist; v.title = track.title; v.album = track.album
        v.durationMs = track.duration > 0 ? String(Int(track.duration * 1000)) : ""
        v.lyrics = track.lyrics ?? ""
        loadingSameTrack = false
        fill(v, track: track)
        pathField?.stringValue = track.fullPath
        pathField?.toolTip = track.fullPath
        window?.title = "Теги: \(track.artist) — \(track.title)"
        showFm(playcount: track.playcount, loved: track.loved, note: "")
        setBusy(true, "читаю теги з файлу…")
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        let finish: @MainActor (Result<TagValues, Error>) -> Void = { [weak self] r in
            guard let self, seq == self.loadSeq else { return }
            switch r {
            case .success(let tv):
                // empty tag fields fall back to the library's (filename-derived) guess
                var m = tv
                if m.artist.isEmpty { m.artist = track.artist }
                if m.title.isEmpty { m.title = track.title }
                if m.album.isEmpty { m.album = track.album }
                if m.durationMs.isEmpty { m.durationMs = v.durationMs }
                self.loadingSameTrack = true    // keep whatever the user typed meanwhile
                self.fill(m, track: track)
                self.loadingSameTrack = false
                self.setBusy(false, "")
            case .failure(let e):
                // still editable, but say so: unread fields would be wiped on save
                self.setBusy(false, "⚠︎ не прочитав теги: \(e.localizedDescription)")
            }
            self.readFm()
        }
        if track.isRemote, let rp = track.remotePath, let host = AppDelegate.shared?.remoteHost(for: rp) {
            Task {
                do { finish(.success(try await TagWriter.readRemote(host: host, path: rp))) }
                catch { finish(.failure(error)) }
            }
        } else {
            let url = track.url
            DispatchQueue.global().async {
                let r = Result { try TagWriter.readLocal(url: url) }
                DispatchQueue.main.async { finish(r) }
            }
        }
    }

    private func fill(_ v: TagValues, track: Track) {
        set("artist", v.artist); set("title", v.title); set("album", v.album)
        set("year", v.year); set("genre", v.genre); set("trackNo", v.trackNo)
        set("durationMs", v.durationMs)
        // no embedded lyrics → offer the cached LRCLIB/Genius text for embedding
        let cached = LyricsCache.shared.get(artist: track.artist, title: track.title)
        let lyr = v.lyrics.isEmpty ? (cached.map { $0.synced.isEmpty ? $0.plain : $0.synced } ?? "") : v.lyrics
        if loadingSameTrack, let tv = lyricsView, tv.string != shownLyrics { return }   // user is editing it
        lyricsView?.string = lyr
        shownLyrics = lyr
    }

    private func setBusy(_ busy: Bool, _ msg: String) {
        saveButton?.isEnabled = !busy
        statusLabel?.stringValue = msg
    }

    /// what the editor itself last put into each field — a field the user has
    /// already changed is never overwritten when the real tags arrive later
    private var shown: [String: String] = [:]
    private var shownLyrics = ""

    private func set(_ k: String, _ v: String) {
        guard let f = fields[k] else { return }
        if let was = shown[k], f.stringValue != was, f.window != nil, loadingSameTrack { return }
        f.stringValue = v
        shown[k] = v
    }
    private var loadingSameTrack = false

    // MARK: Last.fm row

    private func showFm(playcount: Int?, loved: Bool?, note: String) {
        let on = LastFM.shared.isEnabled
        fmReadButton?.isEnabled = on
        fmLoveButton?.isEnabled = on && playcount != nil
        fmLoved = loved == true
        fmLoveButton?.title = fmLoved ? "♥" : "♡"
        if !on { fmLabel?.stringValue = "вимкнено в налаштуваннях"; return }
        let pc = playcount.map { "\($0) прослух." } ?? "—"
        fmLabel?.stringValue = pc + (fmLoved ? " ♥" : "") + (note.isEmpty ? "" : "  · \(note)")
    }

    /// stats for what's in the fields right now (not necessarily saved);
    /// also looks for the track under a swapped/corrected name
    @objc private func readFm() {
        guard LastFM.shared.isEnabled else { showFm(playcount: nil, loved: nil, note: ""); return }
        let a = get("artist"), t = get("title")
        guard !a.isEmpty, !t.isEmpty else { return }
        let seq = loadSeq
        fmApplyButton?.isHidden = true
        fmSuggestion = nil
        fmLabel?.stringValue = "Last.fm: шукаю…"
        Task { @MainActor in
            await LastFM.shared.login()
            let r = await LastFM.shared.bestMatch(artist: a, title: t)
            guard seq == self.loadSeq, a == self.get("artist"), t == self.get("title") else { return }
            if let e = r.exact {
                self.showFm(playcount: e.playcount, loved: e.loved, note: "")
            } else if let kp = LastFM.shared.keyProblem {
                // API refused: fall back to what the local cache remembers
                let c = FmCache.shared.get(artist: a, title: t)
                self.showFm(playcount: c?.playcount, loved: c?.loved,
                            note: (c == nil ? "" : "з кешу · ") + "✗ ключ API потребує Last.fm Pro")
                self.fmLabel?.toolTip = kp + "\nНалаштування → Last.fm: вкажи власний API key."
            } else if let err = LastFM.shared.lastError, err.code != 6 {
                self.showFm(playcount: nil, loved: nil, note: "✗ помилка \(err.code): \(err.message)")
            } else {
                self.showFm(playcount: nil, loved: nil, note: "трек не знайдено на Last.fm")
            }
            if let b = r.better {
                self.fmSuggestion = b
                self.fmApplyButton?.title = "→ \(b.artist) — \(b.title): \(b.playcount)\(b.loved ? " ♥" : "")"
                self.fmApplyButton?.toolTip = "Так цей трек записаний у вашому Last.fm. Підставити в поля (потім Зберегти)"
                self.fmApplyButton?.isHidden = false
            }
        }
    }

    @objc private func applyFmSuggestion() {
        guard let b = fmSuggestion else { return }
        set("artist", b.artist); set("title", b.title)
        fmApplyButton?.isHidden = true
        fmSuggestion = nil
        showFm(playcount: b.playcount, loved: b.loved, note: "незбережено")
    }

    @objc private func swapArtistTitle() {
        let a = get("artist"); set("artist", get("title")); set("title", a)
        readFm()
    }

    @objc private func toggleLove() {
        guard let t = currentTrack else { return }
        var probe = t
        probe.artist = get("artist"); probe.title = get("title")
        let target = !fmLoved
        fmLoveButton?.isEnabled = false
        LastFM.shared.setLoved(probe, loved: target) { [weak self] ok in
            guard let self else { return }
            self.fmLoveButton?.isEnabled = true
            guard ok else { self.statusLabel?.stringValue = "✗ Last.fm не прийняв лайк"; return }
            self.fmLoved = target
            self.fmLoveButton?.title = target ? "♥" : "♡"
            let pc = FmCache.shared.get(artist: probe.artist, title: probe.title)?.playcount
            self.showFm(playcount: pc, loved: target, note: "")
            // reflect in the playlist only if the fields match what's saved
            if probe.artist == t.artist && probe.title == t.title {
                AppDelegate.shared?.applyFmStats(key: AppDelegate.shared?.trackKey(t) ?? "",
                                                 playcount: pc, loved: target)
            }
        }
    }

    // MARK: layout

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 620),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false   // we keep and reuse it; default would over-release
        w.title = "Редактор тегів"
        w.center()
        w.delegate = self
        let v = NSView()
        let rows: [(String, String)] = [("artist", "Артист"), ("title", "Назва"),
                                        ("album", "Альбом"), ("year", "Рік"),
                                        ("genre", "Жанр"), ("trackNo", "№ треку"),
                                        ("durationMs", "Тривалість, мс")]
        let g2 = NSGridView(views: [])
        g2.rowSpacing = 6
        g2.columnSpacing = 8
        for (k, label) in rows {
            let f = NSTextField(string: "")
            f.placeholderString = label
            fields[k] = f
            let l = NSTextField(labelWithString: label); l.font = .systemFont(ofSize: 11)
            g2.addRow(with: [l, f])
        }
        g2.column(at: 1).xPlacement = .fill
        // read-only full path row (selectable so it can be copied)
        let g1 = NSGridView(views: [])
        g1.columnSpacing = 8
        let pathLbl = NSTextField(labelWithString: "Повний шлях"); pathLbl.font = .systemFont(ofSize: 11)
        let pf = NSTextField(string: "")
        pf.isEditable = false
        pf.isSelectable = true
        pf.font = .systemFont(ofSize: 11)
        pf.lineBreakMode = .byTruncatingMiddle
        pathField = pf
        g1.addRow(with: [pathLbl, pf])
        g1.column(at: 1).xPlacement = .fill

        // Last.fm row: stats + love + re-read + "found it under another name"
        func small(_ title: String, _ sel: Selector, _ tip: String) -> NSButton {
            let b = NSButton(title: title, target: self, action: sel)
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            b.toolTip = tip
            return b
        }
        let fmTitle = NSTextField(labelWithString: "Last.fm:")
        fmTitle.font = .systemFont(ofSize: 11, weight: .semibold)
        let fl = NSTextField(labelWithString: "—")
        fl.font = .systemFont(ofSize: 11)
        fl.lineBreakMode = .byTruncatingTail
        fl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        fmLabel = fl
        fmLoveButton = small("♡", #selector(toggleLove), "Лайкнути / зняти лайк на Last.fm")
        fmReadButton = small("Прочитати Last.fm", #selector(readFm),
                             "Підтягнути плейкаунт і лайк для артиста/назви з полів")
        let swap = small("⇄ Артист ↔ Назва", #selector(swapArtistTitle), "Поміняти артиста і назву місцями")
        let fmRow = NSStackView(views: [fmTitle, fl, fmLoveButton!, fmReadButton!, swap])
        fmRow.spacing = 6
        let apply = small("", #selector(applyFmSuggestion), "")
        apply.isHidden = true
        fmApplyButton = apply

        let lyrLabel = NSTextField(labelWithString: "Лірика (USLT)")
        lyrLabel.font = .systemFont(ofSize: 11)
        let tv = NSTextView()
        tv.font = .systemFont(ofSize: 12)
        tv.isRichText = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        lyricsView = tv
        let lscroll = NSScrollView()
        lscroll.documentView = tv
        lscroll.hasVerticalScroller = true
        lscroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        let save = NSButton(title: "Зберегти", target: self, action: #selector(saveTapped))
        save.bezelStyle = .rounded
        save.keyEquivalent = "\r"
        save.toolTip = "Записати теги у файл і оновити плейлист та статистику Last.fm"
        saveButton = save
        let status = NSTextField(labelWithString: "")
        status.font = .systemFont(ofSize: 11)
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel = status
        let btnRow = NSStackView(views: [save, status])
        for sub in [g1, g2, fmRow, apply, lyrLabel, lscroll, btnRow] as [NSView] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(sub)
        }
        NSLayoutConstraint.activate([
            g1.topAnchor.constraint(equalTo: v.topAnchor, constant: 16),
            g1.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 16),
            g1.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -16),
            g2.topAnchor.constraint(equalTo: g1.bottomAnchor, constant: 12),
            g2.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 16),
            g2.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -16),
            fmRow.topAnchor.constraint(equalTo: g2.bottomAnchor, constant: 10),
            fmRow.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 16),
            fmRow.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -16),
            apply.topAnchor.constraint(equalTo: fmRow.bottomAnchor, constant: 4),
            apply.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 16),
            apply.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -16),
            lyrLabel.topAnchor.constraint(equalTo: apply.bottomAnchor, constant: 8),
            lyrLabel.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 16),
            lscroll.topAnchor.constraint(equalTo: lyrLabel.bottomAnchor, constant: 4),
            lscroll.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 16),
            lscroll.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -16),
            btnRow.topAnchor.constraint(equalTo: lscroll.bottomAnchor, constant: 12),
            btnRow.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 16),
            btnRow.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -16),
            btnRow.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -16),
        ])
        w.contentView = v
        window = w
    }

    // MARK: save

    @objc private func saveTapped() {
        guard let t = currentTrack else { return }
        var vals = TagValues()
        vals.artist = get("artist"); vals.title = get("title"); vals.album = get("album")
        vals.year = get("year"); vals.genre = get("genre"); vals.trackNo = get("trackNo")
        vals.durationMs = get("durationMs")
        vals.lyrics = lyricsView?.string ?? ""
        setBusy(true, "запис…")
        let seq = loadSeq
        let done: @MainActor (Error?) -> Void = { [weak self] err in
            guard let self else { return }
            if let err {
                self.setBusy(false, "✗ \(err.localizedDescription)")
                return
            }
            guard let app = AppDelegate.shared else { return }
            let refreshed = app.tagsSaved(original: t, values: vals)
            guard seq == self.loadSeq else { return }
            self.window?.title = "Теги: \(vals.artist) — \(vals.title)"
            self.currentTrack = refreshed ?? t
            guard let nt = refreshed, LastFM.shared.isEnabled, !nt.artist.isEmpty else {
                self.setBusy(false, "✓ збережено"); return
            }
            self.setBusy(false, "✓ збережено · Last.fm…")
            app.refreshFmStats(for: nt) { [weak self] info in
                guard let self, seq == self.loadSeq else { return }
                if let info {
                    self.statusLabel?.stringValue = "✓ збережено"
                    self.showFm(playcount: info.playcount, loved: info.loved, note: "")
                } else {
                    self.statusLabel?.stringValue = "✓ збережено"
                    self.readFm()   // shows the real reason / another spelling
                }
            }
        }
        if t.isRemote, let rp = t.remotePath, let host = AppDelegate.shared?.remoteHost(for: rp) {
            Task {
                do { try await TagWriter.writeRemote(host: host, path: rp, values: vals); done(nil) }
                catch { done(error) }
            }
        } else {
            let url = t.url
            DispatchQueue.global().async {
                let err: Error?
                do { try TagWriter.writeLocal(url: url, values: vals); err = nil } catch { err = error }
                DispatchQueue.main.async { done(err) }
            }
        }
    }

    private func get(_ k: String) -> String {
        (fields[k]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
