"""Audio file server for casting: runs on the music server as `python3 - <root>` (fed via an
SSH heredoc).  Prints one JSON line {"base","secret","version"} and leaves a detached daemon
behind that serves signed URLs to speakers on the LAN.  A running daemon of the same version
and root is reused.  Stdlib only.  Single source of truth: mobile/assets/ holds a copy.

URL: <base>/<sig>/<exp>/<base64url(path)>.<ext>
     sig = hex HMAC-SHA256(secret, exp + "\\n" + path)
Health (used by the launcher): <base>/health/<sig>/<exp>, sig = HMAC(secret, exp + "\\nhealth")
"""
import base64, hashlib, hmac, http.client, ipaddress, json, os, signal, socket, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = 2
PORTS = range(45700, 45720)
IDLE_EXIT = float(os.environ.get("FOOFLO_CAST_IDLE") or 12 * 3600)
CHUNK = 64 * 1024
TYPES = {
    ".mp3": "audio/mpeg", ".flac": "audio/flac", ".m4a": "audio/mp4", ".aac": "audio/aac",
    ".ogg": "audio/ogg", ".oga": "audio/ogg", ".opus": "audio/ogg", ".wav": "audio/wav",
    ".m4b": "audio/mp4", ".alac": "audio/mp4", ".caf": "audio/x-caf", ".wma": "audio/x-ms-wma", ".aif": "audio/aiff", ".aiff": "audio/aiff", ".ape": "audio/x-ape",
}


def state_dir():
    d = os.environ.get("FOOFLO_CAST_STATE") or os.path.join(os.path.expanduser("~"), ".cache", "fooflo-cast")
    os.makedirs(d, mode=0o700, exist_ok=True)
    return d


def sign(secret, msg):
    return hmac.new(secret.encode(), msg.encode(), hashlib.sha256).hexdigest()


def private_lan(addr):
    try:
        a = ipaddress.ip_address(addr)
    except ValueError:
        return False
    return a.is_private and not a.is_loopback and not a.is_link_local


def lan_address():
    # The address the phone reached us on is the one the speaker can reach too.
    parts = os.environ.get("SSH_CONNECTION", "").split()
    if len(parts) >= 3 and private_lan(parts[2]):
        return parts[2]
    # Source address the kernel would use for the default route; sends nothing.
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("10.255.255.255", 9))
        return s.getsockname()[0]
    except OSError:
        try:
            return socket.gethostbyname(socket.gethostname())
        except OSError:
            return "127.0.0.1"
    finally:
        s.close()


def parse_range(header, size):
    """None = no (valid) range, serve everything; (a, b) inclusive; 'bad' = 416."""
    if not header or not header.startswith("bytes="):
        return None
    spec = header[6:].strip()
    if "," in spec or "-" not in spec:
        return None
    a, _, b = spec.partition("-")
    a, b = a.strip(), b.strip()
    try:
        if a == "":
            n = int(b)
            if n <= 0 or size == 0:
                return "bad"
            return (max(0, size - n), size - 1)
        start = int(a)
        end = int(b) if b else size - 1
    except ValueError:
        return None
    if start < 0 or end < start:
        return None if b else "bad"
    if start >= size:
        return "bad"
    return (start, min(end, size - 1))


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 32

    def handle_error(self, request, client_address):
        pass  # clients (speakers) hang up mid-stream all the time


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 120  # a stalled speaker must not hold a thread forever
    server_version = "fooflo-cast"
    sys_version = ""

    def log_message(self, *a):
        pass

    def _reply(self, code, body=b"", ctype="text/plain", extra=()):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in extra:
            self.send_header(k, v)
        self.end_headers()
        if body and self.command != "HEAD":
            self.wfile.write(body)

    def do_HEAD(self):
        self._serve()

    def do_GET(self):
        self._serve()

    def _serve(self):
        try:
            self._route()
        except (BrokenPipeError, ConnectionError, TimeoutError, OSError):
            self.close_connection = True

    def _fresh(self, exp):
        return exp.isdigit() and int(exp) >= time.time()

    def _route(self):
        parts = self.path.split("?", 1)[0].split("/")[1:]
        if len(parts) == 3 and parts[0] == "health":
            ok = self._fresh(parts[2]) and hmac.compare_digest(parts[1], sign(self.server.secret, parts[2] + "\nhealth"))
            if not ok:
                return self._reply(403, b"forbidden")
            self.server.touch()
            body = json.dumps({"version": VERSION, "root": self.server.root}).encode()
            return self._reply(200, body, "application/json")
        if len(parts) != 3:
            return self._reply(404, b"not found")
        sig, exp, name = parts
        stem, dot, ext = name.rpartition(".")
        try:
            path = base64.urlsafe_b64decode(stem + "=" * (-len(stem) % 4)).decode("utf-8")
        except Exception:
            return self._reply(404, b"not found")
        good = hmac.compare_digest(sig, sign(self.server.secret, exp + "\n" + path))
        if not good or not self._fresh(exp):
            return self._reply(403, b"forbidden")
        self.server.touch()
        ctype = TYPES.get("." + ext.lower()) if dot else None
        real = os.path.realpath(path) if os.path.isabs(path) else None
        root = self.server.real_root
        inside = real is not None and (real == root or real.startswith(root.rstrip("/") + "/"))
        if not ctype or not inside or not os.path.isfile(real) or os.path.splitext(real)[1].lower() not in TYPES:
            return self._reply(404, b"not found")
        self._send_file(real, TYPES[os.path.splitext(real)[1].lower()])

    def _send_file(self, real, ctype):
        try:
            f = open(real, "rb")
        except OSError:
            return self._reply(404, b"not found")
        with f:
            size = os.fstat(f.fileno()).st_size
            rng = parse_range(self.headers.get("Range"), size)
            if rng == "bad":
                return self._reply(416, b"", extra=[("Content-Range", "bytes */%d" % size)])
            if rng is None:
                code, a, b = 200, 0, size - 1
            else:
                code, (a, b) = 206, rng
            n = b - a + 1 if size else 0
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(n))
            if code == 206:
                self.send_header("Content-Range", "bytes %d-%d/%d" % (a, b, size))
            self.end_headers()
            if self.command == "HEAD":
                return
            f.seek(a)
            left = n
            while left > 0:
                chunk = f.read(min(CHUNK, left))
                if not chunk:
                    break
                self.wfile.write(chunk)
                left -= len(chunk)


def load_state(sd):
    try:
        with open(os.path.join(sd, "state.json")) as f:
            s = json.load(f)
        return s if isinstance(s, dict) else None
    except (OSError, ValueError):
        return None


def save_state(sd, s):
    p = os.path.join(sd, "state.json")
    tmp = p + ".%d" % os.getpid()
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(s, f)
    os.replace(tmp, p)


def ask_health(st):
    """True/False: is the saved daemon alive and does it answer a signed request."""
    try:
        exp = str(int(time.time()) + 60)
        sig = sign(st["secret"], exp + "\nhealth")
        c = http.client.HTTPConnection("127.0.0.1", int(st["port"]), timeout=2)
        c.request("GET", "/health/%s/%s" % (sig, exp))
        r = c.getresponse()
        data = json.loads(r.read())
        c.close()
        return r.status == 200 and data
    except Exception:
        return False


def result(st):
    return {"base": st["base"], "secret": st["secret"], "version": VERSION}


def bind():
    for port in PORTS:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            s.bind(("0.0.0.0", port))
            s.listen(32)
            return s, port
        except OSError:
            s.close()
    raise SystemExit("no free port in %d-%d" % (PORTS[0], PORTS[-1]))


def run_daemon(sock, secret, root, sd):
    srv = Server(("0.0.0.0", 0), Handler, bind_and_activate=False)
    srv.socket.close()
    srv.socket = sock
    srv.server_address = sock.getsockname()
    srv.secret, srv.root, srv.real_root = secret, root, os.path.realpath(root)
    srv.last = time.time()
    srv.touch = lambda: setattr(srv, "last", time.time())

    def quit_(*_):
        st = load_state(sd)
        if st and st.get("pid") == os.getpid():
            try:
                os.unlink(os.path.join(sd, "state.json"))
            except OSError:
                pass
        os._exit(0)

    def watchdog():
        while True:
            time.sleep(min(60, IDLE_EXIT / 4))
            if time.time() - srv.last > IDLE_EXIT:
                quit_()

    signal.signal(signal.SIGTERM, quit_)
    threading.Thread(target=watchdog, daemon=True).start()
    srv.serve_forever()


def launch(root):
    import fcntl
    root = os.path.abspath(root)
    sd = state_dir()
    lock = os.open(os.path.join(sd, "lock"), os.O_RDWR | os.O_CREAT, 0o600)
    fcntl.flock(lock, fcntl.LOCK_EX)  # a second launch waits and then reuses
    host = os.environ.get("FOOFLO_CAST_HOST") or lan_address()  # may change between launches
    st = load_state(sd)
    if st:
        h = ask_health(st)
        if h and h.get("version") == VERSION and h.get("root") == root and st.get("root") == root:
            st["base"] = "http://%s:%d" % (host, int(st["port"]))
            save_state(sd, st)
            print(json.dumps(result(st)))
            return
        if h:  # alive but old or for another root: replace it
            try:
                os.kill(int(st["pid"]), signal.SIGTERM)
                time.sleep(0.3)
            except Exception:
                pass
    sock, port = bind()
    secret = os.urandom(32).hex()
    base = "http://%s:%d" % (host, port)
    rd, wr = os.pipe()
    if os.fork() == 0:
        os.setsid()
        if os.fork() == 0:
            os.close(rd)
            os.close(lock)  # the flock must not outlive the launcher
            null = os.open(os.devnull, os.O_RDWR)
            for fd in (0, 1, 2):
                os.dup2(null, fd)
            os.write(wr, b"%d" % os.getpid())
            os.close(wr)
            try:
                run_daemon(sock, secret, root, sd)
            finally:
                os._exit(0)
        os._exit(0)
    os.close(wr)
    pid = int(os.read(rd, 32) or 0)
    os.close(rd)
    sock.close()
    if not pid:
        raise SystemExit("daemon did not start")
    st = {"pid": pid, "port": port, "secret": secret, "base": base, "root": root, "version": VERSION}
    save_state(sd, st)
    for _ in range(50):  # wait until it answers, so the caller can use the URL at once
        if ask_health(st):
            break
        time.sleep(0.1)
    print(json.dumps(result(st)))


def main():
    if len(sys.argv) < 2:
        raise SystemExit("usage: python3 - <root>")
    launch(sys.argv[1])
    sys.stdout.flush()
    os.close(1)
    os._exit(0)


main()
