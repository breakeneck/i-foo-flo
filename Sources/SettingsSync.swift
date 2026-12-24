// SettingsSync: the five shared settings (ha_url, ha_token, fm_server, fm_token,
// genius_token) are kept equal between the Mac and the phone through one JSON file on
// the music server, merged by shared/settings.py (run over SSH, everything on stdin).
// Foundation only. Rules: see the contract in docs/MOBILE.md.

import Foundation

/// Where the local values and their change times live.
@MainActor
protocol SettingsStore: AnyObject {
    func value(_ key: String) -> String
    func setValue(_ key: String, _ v: String)
    /// unix seconds of the last change made by the user; 0 = unknown
    func stamp(_ key: String) -> Double
    func setStamp(_ key: String, _ t: Double)
}

@MainActor
final class SettingsSync {
    static let keys = ["ha_url", "ha_token", "fm_server", "fm_token", "genius_token"]

    /// Runs `python3 - --sync` on the server with `stdin` as its standard input; returns stdout.
    typealias Transport = (_ stdin: Data) async throws -> String

    private let store: SettingsStore
    private let transport: Transport
    private let script: () throws -> String
    private let now: () -> Date
    private let delay: TimeInterval
    /// keys whose local value was replaced by a server value
    var onApplied: (([String]) -> Void)?
    /// called with a short text (never with values) when a run fails
    var log: (String) -> Void = { print($0) }

    private var changes: [String: Int] = [:]
    private var running = false
    private var again = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var lastRun = Date.distantPast
    private var scheduled: Task<Void, Never>?

    init(store: SettingsStore, transport: @escaping Transport, script: @escaping () throws -> String,
         now: @escaping () -> Date = { Date() }, delay: TimeInterval = 1) {
        self.store = store
        self.transport = transport
        self.script = script
        self.now = now
        self.delay = delay
    }

    /// The user typed a value in the settings UI. Does nothing when it is the same value.
    /// Otherwise stores it with t = now and syncs in about a second.
    func userSet(_ key: String, _ v: String) {
        precondition(Self.keys.contains(key))
        guard store.value(key) != v else { return }
        store.setValue(key, v)
        store.setStamp(key, now().timeIntervalSince1970)
        changes[key, default: 0] += 1
        scheduled?.cancel()
        let d = delay
        scheduled = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(d * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.sync()
        }
    }

    /// Syncs unless a run finished less than `minInterval` seconds ago.
    func syncIfDue(minInterval: TimeInterval) async {
        if now().timeIntervalSince(lastRun) < minInterval { return }
        await sync()
    }

    /// One run; a request made while another is running makes the running one go again, and
    /// returns when that is done.
    func sync() async {
        if running {
            again = true
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in waiters.append(c) }
            return
        }
        running = true
        repeat {
            again = false
            await runOnce()
        } while again
        running = false
        let w = waiters
        waiters = []
        for c in w { c.resume() }
    }

    private func runOnce() async {
        let started = changes
        var req: [String: Any] = [:]
        for k in Self.keys {
            req[k] = ["v": store.value(k), "t": store.stamp(k)] as [String: Any]
        }
        let out: String
        do {
            let json = try JSONSerialization.data(withJSONObject: req)
            let input = "FBS_PAYLOAD = \"\(json.base64EncodedString())\"\n" + (try script())
            out = try await transport(Data(input.utf8))
        } catch {
            lastRun = now()
            log("settings sync: не вдалося (зв'язок із сервером або скрипт)")
            return
        }
        lastRun = now()
        guard let line = out.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) })
                .last(where: { !$0.isEmpty }),
              let resp = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
            log("settings sync: відповідь сервера не розібрано")
            return
        }
        apply(resp, started: started)
    }

    /// Takes a response entry when its t is larger than the local t, or when its value
    /// differs and the local t is 0; only if the user did not change that key since the
    /// request was sent. Applied silently: no t := now, no echo sync.
    private func apply(_ resp: [String: Any], started: [String: Int]) {
        var applied: [String] = []
        for k in Self.keys {
            guard let e = resp[k] as? [String: Any], let v = e["v"] as? String,
                  let t = (e["t"] as? NSNumber)?.doubleValue, t.isFinite, t >= 0 else { continue }
            if changes[k, default: 0] != started[k, default: 0] { continue }
            let lt = store.stamp(k)
            let lv = store.value(k)
            if t > lt || (v != lv && lt == 0) {
                if v != lv { store.setValue(k, v); applied.append(k) }
                store.setStamp(k, t)
            }
        }
        if !applied.isEmpty { onApplied?(applied) }
    }
}
