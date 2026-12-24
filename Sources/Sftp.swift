// Ssh + SFTP streaming — no third-party deps. Uses system ssh (keys/config
// from ~/.ssh/config) and a tiny loopback HTTP proxy so AVPlayer can stream
// remote files with Range support.

import Foundation

enum Ssh {
    enum SshError: LocalizedError {
        case failed(String)
        var errorDescription: String? { if case .failed(let m) = self { return m }; return nil }
    }
    /// cheap liveness check: nil = reachable, else why not
    static func check(host: String) async -> String? {
        do { _ = try await run(host: host, command: "true", timeout: 12); return nil }
        catch { return error.localizedDescription }
    }

    static func runSync(host: String, command: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host, command]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        var data = Data()
        try p.run()
        let fh = pipe.fileHandleForReading
        while true {
            let chunk = fh.readData(ofLength: 1 << 16)
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw SshError.failed("ssh exit \(p.terminationStatus)") }
        return String(decoding: data, as: UTF8.self)
    }

    /// `input`: bytes sent to the remote command's stdin (the way to pass big payloads:
    /// the command line itself is limited to 128 KiB)
    static func run(host: String, command: String, timeout: TimeInterval = 30, input: Data? = nil) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host, command]
                let pipe = Pipe()
                let errPipe = Pipe()
                p.standardOutput = pipe
                p.standardError = errPipe
                let inPipe = input == nil ? nil : Pipe()
                if let inPipe { p.standardInput = inPipe }
                var data = Data()
                // drain stderr concurrently so a chatty remote can't block on a full pipe
                var errData = Data()
                let errDone = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    errDone.signal()
                }
                do {
                    try p.run()
                    if let inPipe, let input {
                        // written on its own thread: a big payload must not block the reads below
                        // no SIGPIPE when ssh dies first: the write throws instead of killing the app
                        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                        DispatchQueue.global().async {
                            try? inPipe.fileHandleForWriting.write(contentsOf: input)
                            try? inPipe.fileHandleForWriting.close()
                        }
                    }
                    // a hung connection must not hang its caller forever
                    var timedOut = false
                    let killer = DispatchWorkItem { if p.isRunning { timedOut = true; p.terminate() } }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                    defer { killer.cancel() }
                    let fh = pipe.fileHandleForReading
                    while true {
                        let chunk = fh.readData(ofLength: 1 << 16)
                        if chunk.isEmpty { break }
                        data.append(chunk)
                    }
                    p.waitUntilExit()
                    errDone.wait()
                    if timedOut {
                        cont.resume(throwing: SshError.failed("сервер не відповів за \(Int(timeout)) с"))
                    } else if p.terminationStatus == 0 {
                        cont.resume(returning: String(decoding: data, as: UTF8.self))
                    } else {
                        // last meaningful stderr lines (skip ssh's port-forward noise)
                        let err = String(decoding: errData, as: UTF8.self)
                            .split(separator: "\n")
                            .filter { !$0.contains("port forwarding failed") }
                            .suffix(3).joined(separator: " | ")
                        cont.resume(throwing: SshError.failed(
                            "ssh exit \(p.terminationStatus)" + (err.isEmpty ? "" : ": \(err)")))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }
}

// Connection state per ssh host, kept current by a background loop: checks
// every 20 s while online, retries with a growing pause while the link is down.
@MainActor
final class SshMonitor {
    static let shared = SshMonitor()
    enum State: Equatable { case connecting, online, reconnecting(Int) }

    private(set) var states: [String: State] = [:]
    private(set) var errors: [String: String] = [:]
    var onChange: (() -> Void)?
    /// the link came back after being down
    var onReconnected: ((String) -> Void)?
    private var loops: [String: Task<Void, Never>] = [:]

    func watch(_ hosts: Set<String>) {
        for (h, t) in loops where !hosts.contains(h) {
            t.cancel(); loops[h] = nil; states[h] = nil; errors[h] = nil
        }
        for h in hosts where loops[h] == nil { start(h) }
        onChange?()
    }

    /// check right now (manual reconnect, or something just failed)
    func checkNow(_ host: String? = nil) {
        for h in (host.map { [$0] } ?? Array(loops.keys)) where loops[h] != nil {
            loops[h]?.cancel()
            start(h)
        }
        onChange?()
    }

    private func set(_ host: String, _ st: State) {
        guard states[host] != st else { return }
        states[host] = st
        onChange?()
    }

    private func start(_ host: String) {
        var attempt = 0
        if case .reconnecting(let n)? = states[host] { attempt = n } else if states[host] != .online { set(host, .connecting) }
        loops[host] = Task { [weak self] in
            while !Task.isCancelled {
                let err = await Ssh.check(host: host)
                guard let self, !Task.isCancelled else { return }
                let pause: Double
                if let err {
                    attempt += 1
                    self.errors[host] = err
                    self.set(host, .reconnecting(attempt))
                    pause = min(30, Double(1 + attempt * 2))
                } else {
                    let wasDown = attempt > 0
                    attempt = 0
                    self.errors[host] = nil
                    self.set(host, .online)
                    if wasDown { self.onReconnected?(host) }
                    pause = 20
                }
                try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
            }
        }
    }
}

// Loopback HTTP server on a POSIX socket: GET /<token> streams `ssh host
// cat file`; Range: bytes=N- restarts with `tail -c +N+1`. Blocking write()
// gives natural backpressure so we never buffer a whole track.
final class StreamProxy {
    static let shared = StreamProxy()

    private let queue = DispatchQueue(label: "stream.proxy", attributes: .concurrent)
    private var port: UInt16 = 0
    private var streams = NSMapTable<NSString, StreamEntry>(
        keyOptions: .strongMemory, valueOptions: .strongMemory)
    private final class StreamEntry {
        let host: String; let path: String
        var size = 0
        init(_ h: String, _ p: String) { host = h; path = p }
    }

    private init() { start() }

    func url(for host: String, path: String) -> URL {
        let token = String(UUID().uuidString.prefix(8))
        streams.setObject(StreamEntry(host, path), forKey: token as NSString)
        return URL(string: "http://127.0.0.1:\(port)/\(token)")!
    }

    private func start() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        guard bind(fd, withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { UnsafePointer($0) }
        }, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0, listen(fd, 16) == 0 else { return }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        getsockname(fd, withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { UnsafeMutablePointer($0) }
        }, &len)
        port = UInt16(bigEndian: bound.sin_port)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while true {
                let cfd = accept(fd, nil, nil)
                if cfd >= 0 {
                    var nosig: Int32 = 1
                    setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
                }
                if cfd < 0 { break }
                self?.queue.async { self?.serve(cfd) }
            }
        }
    }

    private func serve(_ cfd: Int32) {
        defer { close(cfd) }
        // read request head
        var head = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while head.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = read(cfd, &buf, buf.count)
            if n <= 0 { return }
            head.append(contentsOf: buf[0..<n])
            if head.count > 64_000 { break }
        }
        guard let text = String(data: head, encoding: .utf8),
              let first = text.components(separatedBy: "\r\n").first else { return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET", parts[1].hasPrefix("/") else { return }
        let token = String(parts[1].dropFirst().split(separator: "?").first ?? "")
        guard let entry = streams.object(forKey: token as NSString) else {
            writeAll(cfd, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
            return
        }

        // file size once per entry (cached on the entry)
        var size = entry.size
        if size <= 0 {
                    let out = try? Ssh.runSync(host: entry.host, command: "stat -c%s \(sqt(entry.path))")
                    size = Int((out ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                    entry.size = size
                }

        // parse Range: bytes=START-[END]
        var start = 0, end = size > 0 ? size - 1 : -1, ranged = false
        if let rline = text.components(separatedBy: "\r\n")
            .first(where: { $0.lowercased().hasPrefix("range:") }),
           let spec = rline.range(of: "bytes=").map({ String(rline[$0.upperBound...]) })
            .map({ $0.trimmingCharacters(in: .whitespaces) }) {
            let halves = spec.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
            if let sOpt = halves.first, let sVal = sOpt {
                start = sVal
                if halves.count > 1, let eVal = halves[1] { end = eVal }
                ranged = true
            }
        }
        if size > 0 { end = min(end, size - 1) }
        let length = (size > 0 && end >= start) ? end - start + 1 : -1

        var remoteCmd = start > 0 ? "tail -c +\(start + 1) \(sqt(entry.path))"
                                  : "cat \(sqt(entry.path))"
        if length > 0 { remoteCmd += " | head -c \(length)" }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
                       "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=2", entry.host, remoteCmd]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return }

        if ranged && size > 0 {
            writeAll(cfd, "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mpeg\r\n"
                        + "Accept-Ranges: bytes\r\nContent-Range: bytes \(start)-\(end)/\(size)\r\n"
                        + "Content-Length: \(length)\r\nConnection: close\r\n\r\n")
        } else if size > 0 {
            writeAll(cfd, "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\n"
                        + "Accept-Ranges: bytes\r\nContent-Length: \(size)\r\nConnection: close\r\n\r\n")
        } else {
            writeAll(cfd, "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\n"
                        + "Accept-Ranges: bytes\r\nConnection: close\r\n\r\n")
        }
        let fh = pipe.fileHandleForReading
        while true {
            let chunk = fh.readData(ofLength: 1 << 15)
            if chunk.isEmpty { break }
            if !writeAll(cfd, chunk) { break }   // player hung up
        }
        p.terminationHandler = nil
        if p.isRunning { p.interrupt() }
        p.waitUntilExit()
    }

    @discardableResult
    private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        return data.withUnsafeBytes { raw in
            var ptr = raw.bindMemory(to: UInt8.self).baseAddress!
            var left = raw.count
            while left > 0 {
                let n = write(fd, ptr, left)
                if n <= 0 { return false }
                ptr += n; left -= n
            }
            return true
        }
    }

    @discardableResult
    private func writeAll(_ fd: Int32, _ s: String) -> Bool {
        writeAll(fd, Data(s.utf8))
    }
}