// Home Assistant WebSocket client: one connection kept alive (backoff, pings),
// the media_player entities mirrored through `subscribe_entities`, service calls.
// Foundation only (no AppKit), so it also builds in a test executable.
// Port of mobile/lib/src/ha/ha_client.dart: same rules, same edge cases.

import Foundation

struct HaException: Error, LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

enum HaPhase { case off, connecting, online, authFailed, unreachable }

struct HaStatus: Equatable {
    var phase: HaPhase
    /// readable (Ukrainian) reason for unreachable / authFailed
    var text: String?
    init(_ p: HaPhase, text: String? = nil) { phase = p; self.text = text }
    var isOnline: Bool { phase == .online }
}

/// One media_player entity as last reported by Home Assistant.
struct HaEntity: Equatable {
    var id: String
    var name: String
    /// playing, paused, buffering, idle, off, standby, unavailable, ...
    var state: String
    var volume: Double?
    var muted = false
    var contentId: String?
    var title: String?
    var artist: String?
    var duration: TimeInterval?
    /// position as of `positionAnchor`; see `positionAt`
    var position: TimeInterval?
    /// when `position` was true, in local clock terms: the server's media_position_updated_at,
    /// or the local receive time when that stamp does not look right (server clock skew)
    var positionAnchor: Date?
    var supportedFeatures = 0

    var isPlaying: Bool { state == "playing" }
    var isAvailable: Bool { state != "unavailable" && state != "unknown" }

    func positionAt(_ now: Date) -> TimeInterval? {
        guard var p = position else { return nil }
        if isPlaying, let a = positionAnchor { p += now.timeIntervalSince(a) }
        if let d = duration, p > d { p = d }
        return max(0, p)
    }
}

/// What HaSpeaker needs from Home Assistant; HaClient implements it, tests use a fake.
@MainActor
protocol HaApi: AnyObject {
    var status: HaStatus { get }
    var mediaPlayers: [String: HaEntity] { get }
    /// called on every status or entity change; returns a token for `unobserve`
    func observe(_ f: @escaping @MainActor () -> Void) -> Int
    func unobserve(_ token: Int)
    func callService(domain: String, service: String, entityId: String?, data: [String: Any]?) async throws
}

/// A websocket as the client sees it. Callbacks come on the main actor.
@MainActor
protocol HaSocket: AnyObject {
    var onText: ((String) -> Void)? { get set }
    /// reason is a readable text or nil
    var onClose: ((String?) -> Void)? { get set }
    func send(_ text: String)
    func close()
}

typealias HaConnector = @MainActor (URL) async throws -> HaSocket

/// Turns what the user typed into the websocket address. Accepts a missing scheme
/// (http is assumed, and port 8123 when none is given), a trailing slash, and a full
/// `/api/websocket` address. Nil for empty input.
func haWebSocketURL(_ input: String) -> URL? {
    var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.isEmpty { return nil }
    var defaultPort = false
    if !s.contains("://") { s = "http://" + s; defaultPort = true }
    guard let u = URLComponents(string: s), let host = u.host, !host.isEmpty else { return nil }
    let scheme: String
    switch (u.scheme ?? "").lowercased() {
    case "http", "ws": scheme = "ws"
    case "https", "wss": scheme = "wss"
    default: return nil
    }
    var path = u.path
    if path.hasSuffix("/") { path.removeLast() }
    if path.hasSuffix("/api/websocket") { path.removeLast("/api/websocket".count) }
    var c = URLComponents()
    c.scheme = scheme
    c.host = host
    c.port = u.port ?? (defaultPort ? 8123 : nil)
    c.path = path + "/api/websocket"
    return c.url
}

func haBackoff(_ attempt: Int) -> TimeInterval { Double(min(30, 1 + 2 * attempt)) }

// MARK: async helpers (all on the main actor)

/// Runs `start`, which must call `finish` exactly once with the outcome; fails with
/// `timeoutError` when that takes longer than `seconds`. A result that arrives after
/// the timeout goes to `late`.
@MainActor
func awaitResult<T>(timeout seconds: TimeInterval, timeoutError: Error,
                    late: ((T) -> Void)? = nil,
                    _ start: (@escaping (Result<T, Error>) -> Void) -> Void) async throws -> T {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
        var done = false
        start { r in
            if done {
                if case .success(let v) = r { late?(v) }
                return
            }
            done = true
            cont.resume(with: r)
        }
        if done { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if done { return }
            done = true
            cont.resume(throwing: timeoutError)
        }
    }
}

// MARK: URLSession websocket

@MainActor
final class URLSessionHaSocket: NSObject, HaSocket, URLSessionWebSocketDelegate, URLSessionTaskDelegate {
    var onText: ((String) -> Void)?
    var onClose: ((String?) -> Void)?
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var openCb: ((Result<Void, Error>) -> Void)?
    private var closed = false

    /// Connects and waits for the handshake.
    static func open(_ url: URL) async throws -> HaSocket {
        let s = URLSessionHaSocket()
        try await s.start(url)
        return s
    }

    private func start(_ url: URL) async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        let ses = URLSession(configuration: cfg, delegate: self, delegateQueue: .main)
        session = ses
        let t = ses.webSocketTask(with: url)
        t.maximumMessageSize = 16 * 1024 * 1024
        task = t
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                openCb = { c.resume(with: $0) }
                t.resume()
            }
        } onCancel: {
            Task { @MainActor in self.close() }
        }
        receiveLoop()
    }

    private func receiveLoop() {
        task?.receive { [weak self] result in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.closed else { return }
                    switch result {
                    case .success(let m):
                        if case .string(let s) = m { self.onText?(s) }
                        else if case .data(let d) = m, let s = String(data: d, encoding: .utf8) { self.onText?(s) }
                        self.receiveLoop()
                    case .failure(let e):
                        self.finish(Self.describe(e))
                    }
                }
            }
        }
    }

    private func finish(_ reason: String?) {
        if let cb = openCb {
            openCb = nil
            cb(.failure(HaException(reason ?? "Не вдалося з'єднатися з Home Assistant")))
        }
        guard !closed else { return }
        closed = true
        task?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        task = nil
        onClose?(reason)
    }

    func send(_ text: String) {
        guard !closed else { return }
        task?.send(.string(text)) { [weak self] err in
            guard err != nil else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.finish(nil) } }
        }
    }

    func close() {
        if let cb = openCb { openCb = nil; cb(.failure(CancellationError())) }
        guard !closed else { return }
        closed = true
        task?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
        task = nil
        onClose?(nil)
    }

    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                                didOpenWithProtocol protocol: String?) {
        MainActor.assumeIsolated {
            if let cb = openCb { openCb = nil; cb(.success(())) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated {
            finish(error.map { Self.describe($0) })
        }
    }

    /// readable text; never contains the token or the address
    nonisolated static func describe(_ e: Error) -> String {
        if let h = e as? HaException { return h.message }
        let ns = e as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut: return "Home Assistant не відповідає"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return "Не знайдено адресу Home Assistant"
            case NSURLErrorCannotConnectToHost: return "Home Assistant не приймає з'єднання за цією адресою"
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                return "Немає зв'язку з Home Assistant"
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected:
                return "Помилка захищеного з'єднання з Home Assistant"
            case NSURLErrorBadServerResponse, NSURLErrorBadURL, NSURLErrorUnsupportedURL:
                return "Home Assistant відхилив підключення (перевірте адресу)"
            default: break
            }
        }
        return "Не вдалося з'єднатися з Home Assistant"
    }
}

func ioHaConnector(_ url: URL) async throws -> HaSocket {
    try await URLSessionHaSocket.open(url)
}

// MARK: one connection

private struct AuthInvalid: Error {}

@MainActor
private final class HaConn {
    let sock: HaSocket
    init(_ s: HaSocket) { sock = s }

    private var nextId = 0
    private var pending: [Int: (Result<Any?, Error>) -> Void] = [:]
    private var events: [Int: ([String: Any]) -> Void] = [:]
    private var authCb: ((Result<Void, Error>) -> Void)?
    private var closeWaiters: [() -> Void] = []
    private(set) var closed = false
    var subId: Int?
    /// token accepted: commands work, even before the first sync finished
    private(set) var authed = false
    var lastId: Int { nextId }

    func send(_ m: [String: Any]) {
        if let d = try? JSONSerialization.data(withJSONObject: m), let s = String(data: d, encoding: .utf8) {
            sock.send(s)
        }
    }

    func onMessage(_ raw: String) {
        guard let d = raw.data(using: .utf8),
              let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let type = j["type"] as? String else { return }
        switch type {
        case "auth_ok":
            if let cb = authCb { authCb = nil; cb(.success(())) }
        case "auth_invalid":
            if let cb = authCb { authCb = nil; cb(.failure(AuthInvalid())) }
        case "result":
            guard let id = j["id"] as? Int, let cb = pending.removeValue(forKey: id) else { return }
            if j["success"] as? Bool == true {
                cb(.success(j["result"]))
            } else {
                let e = j["error"] as? [String: Any]
                let msg = (e?["message"] as? String) ?? (e?["code"] as? String) ?? ""
                cb(.failure(HaException(msg.isEmpty ? "Помилка Home Assistant" : msg)))
            }
        case "pong":
            if let id = j["id"] as? Int, let cb = pending.removeValue(forKey: id) { cb(.success(nil)) }
        case "event":
            if let id = j["id"] as? Int, let h = events[id], let ev = j["event"] as? [String: Any] { h(ev) }
        default: break
        }
    }

    func onClosed() {
        guard !closed else { return }
        closed = true
        let err = HaException("З'єднання з Home Assistant закрито")
        let p = pending
        pending = [:]
        for (_, cb) in p { cb(.failure(err)) }
        if let cb = authCb { authCb = nil; cb(.failure(err)) }
        let w = closeWaiters
        closeWaiters = []
        for f in w { f() }
    }

    func dropEvents(_ id: Int) { events[id] = nil }

    func authenticate(_ token: String, timeout: TimeInterval) async throws {
        try await awaitResult(timeout: timeout, timeoutError: HaException("Home Assistant не відповідає")) { (finish: @escaping (Result<Void, Error>) -> Void) in
            authCb = finish
            send(["type": "auth", "access_token": token])
        }
        authed = true
    }

    /// `onStart` gets the message id before anything is sent.
    @discardableResult
    func command(_ msg: [String: Any], timeout: TimeInterval = 20,
                 onEvent: (([String: Any]) -> Void)? = nil,
                 onStart: ((Int) -> Void)? = nil) async throws -> Any? {
        if closed { throw HaException("Немає з'єднання з Home Assistant") }
        nextId += 1
        let id = nextId
        onStart?(id)
        if let onEvent { events[id] = onEvent }
        defer { pending[id] = nil }
        let r: Result<Any?, Error>
        do {
            let v: Any? = try await awaitResult(timeout: timeout, timeoutError: HaException("Home Assistant не відповідає")) { (finish: @escaping (Result<Any?, Error>) -> Void) in
                pending[id] = finish
                var m = msg
                m["id"] = id
                send(m)
            }
            r = .success(v)
        } catch { r = .failure(error) }
        return try r.get()
    }

    /// returns when the connection closed or `seconds` passed
    func idle(_ seconds: TimeInterval) async {
        if closed { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            var done = false
            let fire = { if !done { done = true; c.resume() } }
            closeWaiters.append(fire)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                fire()
            }
        }
    }
}

/// One entity as raw state + attributes, with the position anchor logic.
private final class RawEntity {
    var state: String
    var attrs: [String: Any]
    var anchor: Date?
    private var stamp: String?
    private var stampSeen = false
    init(_ s: String, _ a: [String: Any]) { state = s; attrs = a }

    /// Decides which local time the media position belongs to. A stamp from the future,
    /// or (for live pushes) one far in the past, means the server clock differs from
    /// ours: use the receive time instead.
    func reanchor(_ now: Date, fresh: Bool) {
        let raw = attrs["media_position_updated_at"] as? String
        if stampSeen, raw == stamp, anchor != nil { return }
        stampSeen = true
        stamp = raw
        let t = raw.flatMap(parseHaDate)
        if let t, t <= now.addingTimeInterval(3),
           !(fresh && now.timeIntervalSince(t) > 5),
           now.timeIntervalSince(t) <= 24 * 3600 {
            anchor = t
        } else {
            anchor = now
        }
    }

    func build(_ id: String) -> HaEntity {
        func secs(_ k: String) -> TimeInterval? { (attrs[k] as? NSNumber)?.doubleValue }
        func text(_ k: String) -> String? {
            guard let v = attrs[k], !(v is NSNull) else { return nil }
            return "\(v)"
        }
        let name = text("friendly_name")
        var vol: Double?
        if let v = (attrs["volume_level"] as? NSNumber)?.doubleValue { vol = min(1, max(0, v)) }
        return HaEntity(id: id, name: (name?.isEmpty == false) ? name! : id, state: state, volume: vol,
                        muted: attrs["is_volume_muted"] as? Bool == true, contentId: text("media_content_id"),
                        title: text("media_title"), artist: text("media_artist"),
                        duration: secs("media_duration"), position: secs("media_position"),
                        positionAnchor: anchor,
                        supportedFeatures: (attrs["supported_features"] as? NSNumber)?.intValue ?? 0)
    }
}

private let isoFrac: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
}()
private let isoPlain: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
}()

/// HA stamps have microseconds ("...:00.123456+00:00"); the formatter wants at most 3 digits.
func parseHaDate(_ s: String) -> Date? {
    var t = s
    if let r = t.range(of: "\\.\\d+", options: .regularExpression) {
        let digits = t[t.index(after: r.lowerBound)..<r.upperBound]
        let cut = String(digits.prefix(3)).padding(toLength: 3, withPad: "0", startingAt: 0)
        t.replaceSubrange(r, with: "." + cut)
    }
    return isoFrac.date(from: t) ?? isoPlain.date(from: t)
}

// MARK: client

@MainActor
final class HaClient: HaApi {
    private let connector: HaConnector
    let connectTimeout: TimeInterval
    let pingInterval: TimeInterval
    let pingTimeout: TimeInterval
    private let backoff: (Int) -> TimeInterval
    private let nowFn: () -> Date

    init(connector: HaConnector? = nil, connectTimeout: TimeInterval = 10, pingInterval: TimeInterval = 30,
         pingTimeout: TimeInterval = 10, backoff: ((Int) -> TimeInterval)? = nil, now: (() -> Date)? = nil) {
        self.connector = connector ?? { try await ioHaConnector($0) }
        self.connectTimeout = connectTimeout
        self.pingInterval = pingInterval
        self.pingTimeout = pingTimeout
        self.backoff = backoff ?? haBackoff
        self.nowFn = now ?? { Date() }
    }

    private(set) var status = HaStatus(.off)
    private(set) var mediaPlayers: [String: HaEntity] = [:]
    private var observers: [Int: @MainActor () -> Void] = [:]
    private var nextToken = 0

    func observe(_ f: @escaping @MainActor () -> Void) -> Int {
        nextToken += 1
        observers[nextToken] = f
        return nextToken
    }
    func unobserve(_ token: Int) { observers[token] = nil }
    private func notify() { for f in Array(observers.values) { f() } }

    private var url: URL?
    private var token = ""
    private var gen = 0
    private var conn: HaConn?
    private var raws: [String: RawEntity] = [:]
    private var wake: (() -> Void)?
    private var reachedOnline = false
    private var running = false

    private func setStatus(_ s: HaStatus) {
        if status != s { status = s; notify() }
    }

    private func publish() {
        var out: [String: HaEntity] = [:]
        for (k, v) in raws { out[k] = v.build(k) }
        mediaPlayers = out
        notify()
    }

    /// Starts (or restarts) the connection. Empty url or token turns it off.
    func configure(_ urlText: String, _ token: String) {
        let u = haWebSocketURL(urlText)
        let tok = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u, !tok.isEmpty else {
            stop()
            setStatus(HaStatus(.off))
            return
        }
        if u == url, tok == self.token, running { return }
        stop()
        url = u
        self.token = tok
        running = true
        setStatus(HaStatus(.connecting))
        let g = gen
        Task { @MainActor in await self.run(g) }
    }

    private func stop() {
        gen += 1
        running = false
        wakeUp()
        let c = conn
        conn = nil
        c?.sock.close()
        c?.onClosed()
        raws = [:]
        publish()
    }

    /// App came back to the foreground: reconnect now or verify the link.
    func resume() async {
        guard running else { return }
        guard let c = conn else { wakeUp(); return }
        do { try await c.command(["type": "ping"], timeout: 3) } catch { c.sock.close() }
    }

    /// Re-reads the list of media players (new speakers show up).
    func refreshPlayers() async {
        guard let c = conn, status.isOnline else { return }
        try? await sync(c)
    }

    func callService(domain: String, service: String, entityId: String? = nil, data: [String: Any]? = nil) async throws {
        guard let c = conn, c.authed, !c.closed else { throw HaException("Немає з'єднання з Home Assistant") }
        var m: [String: Any] = ["type": "call_service", "domain": domain, "service": service]
        if let data { m["service_data"] = data }
        if let entityId { m["target"] = ["entity_id": entityId] }
        try await c.command(m)
    }

    /// One-off test for the settings page; returns how many media players the token can see.
    func check(_ urlText: String, _ token: String) async throws -> Int {
        guard let u = haWebSocketURL(urlText) else { throw HaException("Невірна адреса Home Assistant") }
        let tok = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if tok.isEmpty { throw HaException("Вкажіть токен") }
        let sock: HaSocket
        do { sock = try await connect(u) } catch { throw HaException(URLSessionHaSocket.describe(error)) }
        let c = HaConn(sock)
        sock.onText = { [weak c] in c?.onMessage($0) }
        sock.onClose = { [weak c] _ in c?.onClosed() }
        defer { sock.close() }
        do {
            try await c.authenticate(tok, timeout: connectTimeout)
            let states = try await c.command(["type": "get_states"])
            guard let list = states as? [[String: Any]] else { return 0 }
            return list.filter { ($0["entity_id"] as? String)?.hasPrefix("media_player.") == true }.count
        } catch is AuthInvalid {
            throw HaException("Токен не прийнято")
        } catch {
            throw HaException(URLSessionHaSocket.describe(error))
        }
    }

    func dispose() { stop(); observers = [:] }

    // MARK: connection loop

    private func connect(_ u: URL) async throws -> HaSocket {
        try await awaitResult(timeout: connectTimeout, timeoutError: HaException("Home Assistant не відповідає"),
                              late: { (s: HaSocket) in s.close() }) { (finish: @escaping (Result<HaSocket, Error>) -> Void) in
            Task { @MainActor in
                do { finish(.success(try await self.connector(u))) } catch { finish(.failure(error)) }
            }
        }
    }

    private func run(_ g: Int) async {
        var attempt = 0
        while g == gen {
            var why: String?
            reachedOnline = false
            do {
                guard let u = url else { return }
                let sock = try await connect(u)
                if g != gen { sock.close(); return }
                try await session(sock, g)
            } catch is AuthInvalid {
                if g == gen {
                    setStatus(HaStatus(.authFailed, text: "Токен не прийнято Home Assistant"))
                }
                return // retrying cannot help
            } catch {
                why = URLSessionHaSocket.describe(error)
            }
            if g != gen { return }
            if reachedOnline { attempt = 0 }
            attempt += 1
            setStatus(HaStatus(.unreachable, text: why ?? "З'єднання з Home Assistant втрачено"))
            await sleep(backoff(attempt))
            if g == gen { setStatus(HaStatus(.connecting)) }
        }
    }

    private func session(_ sock: HaSocket, _ g: Int) async throws {
        let c = HaConn(sock)
        sock.onText = { [weak c] in c?.onMessage($0) }
        sock.onClose = { [weak c] _ in c?.onClosed() }
        conn = c
        defer {
            if conn === c { conn = nil }
            c.onClosed()
            sock.close()
        }
        try await c.authenticate(token, timeout: connectTimeout)
        try await sync(c)
        reachedOnline = true
        if g == gen { setStatus(HaStatus(.online)) }
        while g == gen && !c.closed {
            await c.idle(pingInterval)
            if g != gen || c.closed { break }
            do { try await c.command(["type": "ping"], timeout: pingTimeout) } catch { break }
        }
        if g == gen && !c.closed { throw HaException("З'єднання з Home Assistant втрачено") }
        if g == gen { throw HaException("З'єднання з Home Assistant закрито") }
    }

    /// get_states to learn which entities are media players, then subscribe to exactly
    /// those. (An empty entity_ids list would mean "everything".)
    private func sync(_ c: HaConn) async throws {
        let states = try await c.command(["type": "get_states"])
        let now = nowFn()
        var fresh: [String: RawEntity] = [:]
        for s in (states as? [[String: Any]]) ?? [] {
            guard let id = s["entity_id"] as? String, id.hasPrefix("media_player.") else { continue }
            let r = RawEntity("\(s["state"] ?? "")", (s["attributes"] as? [String: Any]) ?? [:])
            r.reanchor(now, fresh: false)
            fresh[id] = r
        }
        if let old = c.subId {
            c.subId = nil
            c.dropEvents(old)
            _ = try? await c.command(["type": "unsubscribe_events", "subscription": old])
        }
        raws = fresh
        publish()
        if fresh.isEmpty { return }
        var first = true
        try await c.command(["type": "subscribe_entities", "entity_ids": fresh.keys.sorted()],
                            onEvent: { [weak self] ev in
                                self?.onEvent(ev, fresh: !first)
                                first = false
                            },
                            onStart: { c.subId = $0 })
    }

    private func onEvent(_ ev: [String: Any], fresh: Bool) {
        let now = nowFn()
        var changed = false
        if let add = ev["a"] as? [String: Any] {
            for (id, v) in add {
                guard id.hasPrefix("media_player."), let m = v as? [String: Any] else { continue }
                let r = RawEntity("\(m["s"] ?? "")", (m["a"] as? [String: Any]) ?? [:])
                r.reanchor(now, fresh: fresh)
                raws[id] = r
                changed = true
            }
        }
        if let diffs = ev["c"] as? [String: Any] {
            for (id, d) in diffs {
                guard let r = raws[id], let dm = d as? [String: Any] else { continue }
                var plus: [[String: Any]] = []
                if let p = dm["+"] as? [String: Any] { plus = [p] } else if let p = dm["+"] as? [[String: Any]] { plus = p }
                for p in plus {
                    if let s = p["s"] { r.state = "\(s)" }
                    if let a = p["a"] as? [String: Any] { r.attrs.merge(a) { $1 } }
                }
                if let minus = dm["-"] as? [String: Any], let keys = minus["a"] as? [Any] {
                    for k in keys { r.attrs.removeValue(forKey: "\(k)") }
                }
                r.reanchor(now, fresh: true)
                changed = true
            }
        }
        if let gone = ev["r"] as? [Any] {
            for id in gone where raws.removeValue(forKey: "\(id)") != nil { changed = true }
        }
        if changed { publish() }
    }

    private func sleep(_ seconds: TimeInterval) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            var done = false
            let fire = { if !done { done = true; c.resume() } }
            wake = fire
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                fire()
            }
        }
    }

    private func wakeUp() { let w = wake; wake = nil; w?() }
}
