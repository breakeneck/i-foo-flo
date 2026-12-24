// Lyrics assistant — runs the locally installed Claude Code CLI (`claude -p`),
// so no API key is needed: it uses whatever account `claude` is logged into.
// Interprets lyrics, answers questions about them, reads songmeanings.com
// (prefetched here: song summary + user comments) and can search the web.

import Foundation

@MainActor
final class LyricsAI {
    static let shared = LyricsAI()

    struct Context {
        var key: String          // conversation identity (track + header)
        var artist: String
        var title: String
        var album: String
        var lyrics: String
    }

    enum AIError: LocalizedError {
        case noCLI, failed(String), timeout
        var errorDescription: String? {
            switch self {
            case .noCLI: return "не знайшов команду claude (Налаштування → AI: шлях)"
            case .failed(let m): return m
            case .timeout: return "claude не відповів за 4 хв"
            }
        }
    }

    private var sessionID: String?
    private var contextKey = ""
    private(set) var busy = false
    private var proc: Process?

    func reset() { sessionID = nil; contextKey = "" }

    static let translatePrompt = """
        Переклади текст цієї пісні українською. Іде строфа за строфою, рядок за рядком, \
        зберігай поділ на строфи; переклад точний за змістом, але природною мовою (не дослівно, \
        якщо так незрозуміло). Ідіоми, сленг і гру слів — переклади за змістом і коротко поясни \
        в примітці в кінці. Якщо тексту вище немає або він явно не той — знайди правильний у вебі. \
        Якщо пісня вже українською — так і скажи одним рядком. Тільки переклад і примітки, без вступу.
        """

    static let interpretPrompt = """
        Розтлумач цю пісню: про що вона, головна ідея, ключові образи й рядки (коротко цитуй), \
        контекст створення, якщо відомий. Використай тлумачення й коментарі з songmeanings \
        (вони нижче, якщо знайшлись) і, за потреби, пошук у вебі. Якщо текст французькою/іншою \
        мовою — поясни сенс українською.
        """

    private static let system = """
        You are the lyrics companion inside the user's desktop music player (this is not a coding \
        session; never touch files). The listener asks about the song that is playing: meaning, \
        translation, slang, references, the story behind it. Answer in the language the user writes \
        in (usually Ukrainian), concretely and fairly briefly; quote only the short lines you discuss, \
        never the full lyrics. songmeanings.com user comments often carry the real story — when \
        provided, use them and say when an insight comes from a commenter. Use WebSearch/WebFetch for \
        anything else (interviews, annotations, Wikipedia). Don't invent background facts; if sources \
        disagree, say so. Plain text with light markdown (bold/italic) only — no headings or tables.
        """

    /// `claude` binary: settings override, else the usual install locations
    /// (apps launched from Finder/Launchpad don't get the shell's PATH)
    static func cliPath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var cands = [Config.shared.aiClaudePath]
        cands += ["\(home)/.local/bin/claude", "\(home)/.claude/local/claude",
                  "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        return cands.first { !$0.isEmpty && FileManager.default.isExecutableFile(atPath: $0) }
    }

    func cancel() { proc?.terminate() }

    /// what a song's AI note is; rawValue = local DB kind, tagKey = the key in notes.db / old file tags
    enum Kind: String, CaseIterable {
        case interpretation, translation, chat
        case words     // hidden per-word glossary (popup on a word click), made with the translation
        var tagKey: String {
            switch self {
            case .interpretation: return "INTERPRETATION"
            case .translation: return "TRANSLATION"
            case .chat: return "AI_CHAT"
            case .words: return "WORD_TRANSLATIONS"
            }
        }
    }

    static func prompt(for kind: Kind) -> String {
        switch kind {
        case .translation: return translatePrompt
        case .words: return wordsPrompt
        default: return interpretPrompt
        }
    }

    static let wordsPrompt = """
        Склади словник до тексту цієї пісні: КОЖНЕ різне слово з тексту (кожне лише раз, \
        включно зі службовими), з українським перекладом саме в тому значенні, в якому воно \
        вжите в пісні. Формат — суворо, без вступу й без нічого іншого, рядок на слово:
        `слово | переклад`
        Слово — маленькими літерами, точно як написано в тексті, разом з апострофом чи дефісом, \
        якщо вони є (l'amour, c'est, peut-être, gonna). Для граматичних форм (дієвідміна, множина, \
        рід) після перекладу в дужках — початкова форма та її значення, напр. \
        `tais | замовкни (taire — мовчати)`. Сленг і ідіоматичні вживання — коротко поясни в дужках. \
        Якщо пісня українською — не пиши нічого.
        """

    /// "word | translation" lines → [lowercased word: translation]
    static func parseWords(_ s: String) -> [String: String] {
        var d: [String: String] = [:]
        for line in s.components(separatedBy: "\n") {
            guard let bar = line.firstIndex(of: "|") else { continue }
            let w = normWord(String(line[..<bar]))
            let t = line[line.index(after: bar)...].trimmingCharacters(in: .whitespaces)
            if !w.isEmpty, !t.isEmpty, d[w] == nil { d[w] = t }
        }
        return d
    }

    static func normWord(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters).subtracting(CharacterSet(charactersIn: "'-")))
            .trimmingCharacters(in: .whitespaces)
    }

    /// first-turn context: the song, its lyrics, songmeanings page
    private func songBlock(_ ctx: Context, progress: @escaping (String) -> Void,
                           songmeanings: Bool) async -> String {
        var sm: String?
        if songmeanings {
            progress("читаю songmeanings…")
            sm = await SongMeanings.lookup(artist: ctx.artist, title: ctx.title)
        }
        let lyr = ctx.lyrics.trimmingCharacters(in: .whitespacesAndNewlines)
        var s = """
            <now_playing>
            artist: \(ctx.artist)
            title: \(ctx.title)
            album: \(ctx.album.isEmpty ? "—" : ctx.album)
            </now_playing>
            <lyrics_shown_in_player>
            \(lyr.isEmpty ? "(none found)" : lyr)
            </lyrics_shown_in_player>
            """
        if songmeanings {
            s += "\n<songmeanings>\n\(sm ?? "(nothing found on songmeanings.com)")\n</songmeanings>"
        }
        return s
    }

    /// interpretation / translation: a fresh one-off conversation each time
    /// (never mixes with the chat), several can run at once
    func generate(_ kind: Kind, ctx: Context, prompt: String? = nil,
                  progress: @escaping (String) -> Void) async throws -> String {
        let block = await songBlock(ctx, progress: progress, songmeanings: kind == .interpretation)
        return try await call(prompt: block + "\n\n" + (prompt ?? Self.prompt(for: kind)), resume: nil,
                              progress: progress).text
    }

    /// line-by-line translation: the answer maps 1:1 onto the lyric lines
    /// (so clicks/playback can highlight the matching line in both panes)
    static func alignedTranslatePrompt(_ lines: [String]) -> String {
        var numbered = ""
        for (i, l) in lines.enumerated() where !l.trimmingCharacters(in: .whitespaces).isEmpty {
            numbered += "\(i)| \(l)\n"
        }
        return """
            Переклади текст цієї пісні українською — КОЖЕН пронумерований рядок окремо, \
            точно за змістом, але природною мовою. Нічого не пропускай, не об'єднуй і не \
            переставляй рядки, навіть якщо вони повторюються.
            Формат відповіді — суворо, без вступу: для кожного рядка нижче `N| переклад` \
            (N — той самий номер). Після всіх рядків — окремий рядок `---`, а під ним короткі \
            примітки про ідіоми, сленг і гру слів (якщо їх немає — нічого після `---`). \
            Якщо пісня вже українською — повтори рядки як є. Пропущені номери — це порожні \
            рядки між строфами, про них нічого не пиши.

            <numbered_lines>
            \(numbered)</numbered_lines>
            """
    }

    /// chat about the song; `history` = saved Q&A (fed back in when the
    /// claude session is gone, e.g. after a restart)
    func ask(_ question: String, ctx: Context, history: String,
             progress: @escaping (String) -> Void) async throws -> String {
        busy = true
        defer { busy = false }
        if ctx.key != contextKey { sessionID = nil; contextKey = ctx.key }
        var prompt = question
        if sessionID == nil {
            var block = await songBlock(ctx, progress: progress, songmeanings: true)
            let h = history.trimmingCharacters(in: .whitespacesAndNewlines)
            if !h.isEmpty { block += "\n<earlier_questions_and_answers>\n\(h)\n</earlier_questions_and_answers>" }
            prompt = block + "\n\n" + question
        }
        let r = try await call(prompt: prompt, resume: sessionID, progress: progress)
        if let sid = r.session { sessionID = sid }
        return r.text
    }

    private func call(prompt: String, resume: String?,
                      progress: @escaping (String) -> Void) async throws -> (text: String, session: String?) {
        guard let cli = Self.cliPath() else { throw AIError.noCLI }
        var args = ["-p", "--output-format", "json",
                    "--tools", "WebSearch", "WebFetch",
                    "--allowedTools", "WebSearch", "WebFetch",
                    "--strict-mcp-config",
                    "--append-system-prompt", Self.system,
                    "--model", Config.shared.aiModel]
        if let sid = resume { args += ["--resume", sid] }
        let started = Date()
        let tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in progress("claude думає… \(Int(Date().timeIntervalSince(started))) с") }
        }
        defer { tick.invalidate() }
        let out = try await run(cli, args: args, stdin: prompt)
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any] else {
            throw AIError.failed("незрозуміла відповідь claude: \(out.prefix(200))")
        }
        let result = obj["result"] as? String ?? ""
        if obj["is_error"] as? Bool == true {
            throw AIError.failed("claude: " + (result.isEmpty ? (obj["terminal_reason"] as? String ?? "помилка") : result))
        }
        return (result, obj["session_id"] as? String)
    }

    private func run(_ cli: String, args: [String], stdin: String) async throws -> String {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FooBarSwift/ai", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = args
        p.currentDirectoryURL = dir   // neutral cwd: no project CLAUDE.md, no repo
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:"
            + "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin"
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        proc = p
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global().async {
                do { try p.run() } catch { cont.resume(throwing: error); return }
                inPipe.fileHandleForWriting.write(Data(stdin.utf8))
                try? inPipe.fileHandleForWriting.close()
                var errData = Data()
                let errDone = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    errData = errPipe.fileHandleForReading.readDataToEndOfFile(); errDone.signal()
                }
                let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 240, execute: killer)
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                killer.cancel()
                errDone.wait()
                let out = String(decoding: data, as: UTF8.self)
                if p.terminationReason == .uncaughtSignal && out.isEmpty {
                    cont.resume(throwing: AIError.timeout); return
                }
                if out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let err = String(decoding: errData.suffix(400), as: UTF8.self)
                    cont.resume(throwing: AIError.failed("claude exit \(p.terminationStatus): \(err)")); return
                }
                cont.resume(returning: out)
            }
        }
    }
}

// MARK: - songmeanings.com (no public API any more → read the HTML)

enum SongMeanings {
    struct Page {
        var title: String, about: String, lyrics: String, comments: [String]
        var asText: String {
            var s = "PAGE: \(title)\n"
            if !about.isEmpty { s += "\nABOUT SONG:\n\(about)\n" }
            s += "\nLYRICS:\n\(lyrics.isEmpty ? "(none)" : lyrics)\n"
            s += "\nTOP COMMENTS (\(comments.count)):\n"
            for (i, c) in comments.enumerated() { s += "\n[\(i + 1)] \(c)\n" }
            return String(s.prefix(40000))
        }
    }

    /// best songmeanings page for artist/title as prompt text (nil = nothing)
    static func lookup(artist: String, title: String) async -> String? {
        guard let hits = await search("\(artist) \(title)"), !hits.isEmpty else { return nil }
        // prefer a hit whose title matches; else the top match
        let want = title.lowercased().folding(options: .diacriticInsensitive, locale: nil)
        let hit = hits.first { $0.title.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            .contains(want) } ?? hits[0]
        guard let u = validURL(hit.url), let p = await page(u) else { return nil }
        guard p.title.lowercased().folding(options: .diacriticInsensitive, locale: nil)
                .contains(want) else { return nil }   // wrong song: better nothing than noise
        return "URL: \(hit.url)\n" + p.asText
    }

    static func validURL(_ s: String?) -> URL? {
        guard let s, let u = URL(string: s), u.scheme == "https",
              let h = u.host, h == "songmeanings.com" || h.hasSuffix(".songmeanings.com"),
              u.path.hasPrefix("/songs/view/") else { return nil }
        return u
    }

    private static func get(_ url: URL) async -> String? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) "
                     + "Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func search(_ q: String) async -> [(title: String, url: String)]? {
        var c = URLComponents(string: "https://songmeanings.com/query/")!
        c.queryItems = [URLQueryItem(name: "query", value: q), URLQueryItem(name: "type", value: "all")]
        guard let url = c.url, let html = await get(url) else { return nil }
        var out: [(String, String)] = []
        var seen = Set<String>()
        let re = try! NSRegularExpression(pattern: #"<a class="(?:comment-title|group-row-title search-row-title)" href="(/songs/view/\d+/)"[^>]*>([^<]*)"#)
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let r1 = Range(m.range(at: 1), in: html), let r2 = Range(m.range(at: 2), in: html) else { continue }
            let path = String(html[r1])
            guard seen.insert(path).inserted else { continue }
            var t = decode(String(html[r2])).trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { t = "(top match)" }
            out.append((t, "https://songmeanings.com" + path))
            if out.count >= 10 { break }
        }
        return out
    }

    static func page(_ url: URL) async -> Page? {
        guard let html = await get(url) else { return nil }
        let title = firstMatch(#"<title>([^<]*)</title>"#, html).map(decode) ?? url.absoluteString
        // lyrics: the white-space:normal content div, up to the snippet/edit UI
        var lyrics = ""
        if let a = html.range(of: #"class="content" style="white-space: normal"#) {
            var seg = String(html[a.upperBound...])
            for stop in ["Log in to start a snippet", "lyric-editing", "<form", "comment-container"] {
                if let r = seg.range(of: stop) { seg = String(seg[..<r.lowerBound]) }
            }
            seg = seg.replacingOccurrences(of: #"(?s)<div class='em.*?</div>"#, with: "", options: .regularExpression)
            lyrics = strip(seg, keepBreaks: true)
            if let gt = lyrics.firstIndex(of: ">"), lyrics.distance(from: lyrics.startIndex, to: gt) < 80 {
                lyrics = String(lyrics[lyrics.index(after: gt)...])   // tail of the opening tag
            }
            lyrics = lyrics.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .joined(separator: "\n")
                .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // "About Song" summary block
        var about = ""
        let flat = strip(html, keepBreaks: false)
        if let r = flat.range(of: "About Song") {
            about = String(flat[r.upperBound...].prefix(1500)).trimmingCharacters(in: .whitespaces)
        }
        // user comments (meanings)
        var comments: [String] = []
        let re = try! NSRegularExpression(pattern: #"(?s)class="comment-usertext[^"]*"[^>]*>(.*?)</div>"#)
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let r = Range(m.range(at: 1), in: html) else { continue }
            let c = strip(String(html[r]), keepBreaks: false)
            if c.count > 20 { comments.append(String(c.prefix(1500))) }
            if comments.count >= 25 { break }
        }
        return Page(title: title, about: about, lyrics: lyrics, comments: comments)
    }

    private static func firstMatch(_ p: String, _ s: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: p),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    private static func strip(_ html: String, keepBreaks: Bool) -> String {
        var s = html.replacingOccurrences(of: #"(?is)<script.*?</script>|<style.*?</style>"#, with: "",
                                          options: .regularExpression)
        if keepBreaks {
            s = s.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        }
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: keepBreaks ? "" : " ", options: .regularExpression)
        s = decode(s)
        if !keepBreaks {
            s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decode(_ s: String) -> String {
        var t = s
        for (k, v) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#039;", "'"),
                       ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " "), ("&rsquo;", "’"), ("&lsquo;", "‘"),
                       ("&ldquo;", "“"), ("&rdquo;", "”"), ("&hellip;", "…"), ("&mdash;", "—"), ("&ndash;", "–"), ("&rarr;", "→")] {
            t = t.replacingOccurrences(of: k, with: v)
        }
        // numeric entities
        let re = try! NSRegularExpression(pattern: #"&#(x?[0-9a-fA-F]+);"#)
        for m in re.matches(in: t, range: NSRange(t.startIndex..., in: t)).reversed() {
            guard let r = Range(m.range, in: t), let r1 = Range(m.range(at: 1), in: t) else { continue }
            let n = String(t[r1])
            let v = n.hasPrefix("x") ? UInt32(n.dropFirst(), radix: 16) : UInt32(n)
            if let v, let u = Unicode.Scalar(v) { t.replaceSubrange(r, with: String(Character(u))) }
        }
        return t
    }
}
