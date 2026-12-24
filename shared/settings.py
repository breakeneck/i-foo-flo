"""Settings shared by the Mac app and the phone app, kept on the music server. Stdlib only.

SYNC: `python3 - --sync` with the script on stdin and the request prepended to it as one line
`FBS_PAYLOAD = "<base64 of JSON>"` (same way as notes.py --put; nothing, tokens included, ever
goes on the command line). Request: {"<key>": {"v": "<string>", "t": <unix seconds, 0 = unknown>}}.
Keys: ha_url, ha_token, fm_server, fm_token, genius_token. An unknown key in the request, or a
malformed entry, exits 1 and writes nothing. Unknown keys already in the file are kept.
Merge per key: the larger t wins, on a tie the server's entry stays. A request entry with t=0
and an empty v is ignored; t=0 with a value is stored only when the server has no entry for
the key. An empty v with t>0 is a deliberate clearing: stored, and it spreads. A t more than a
day in the future is clamped to the server's now. The last stdout line is the merged
{"key": {"v","t"}} of the known keys the server holds. A corrupt file exits 1 with a message
on stderr and is left untouched. Values are never printed to stderr.

FILE: env FOOFLO_SETTINGS, else ~/.config/fooflo/settings.json. A missing directory is created
0700, the file is 0600 from its first byte, replaced atomically; a side lock file serialises
concurrent syncs.
"""
import sys, os, json, math, time, base64, fcntl

KEYS = ("ha_url", "ha_token", "fm_server", "fm_token", "genius_token")
DAY = 86400


def path():
    p = os.environ.get("FOOFLO_SETTINGS")
    return p or os.path.join(os.path.expanduser("~"), ".config", "fooflo", "settings.json")


def number(x):
    if isinstance(x, bool) or not isinstance(x, (int, float)) or not math.isfinite(x):
        raise ValueError("bad number")
    return float(x)


def entry(e):
    if not isinstance(e, dict) or not isinstance(e.get("v"), str):
        raise ValueError("bad entry")
    return {"v": e["v"], "t": max(0.0, number(e.get("t", 0)))}


def parse_request():
    try:
        raw = FBS_PAYLOAD  # noqa: F821 - prepended to this script by the caller
    except NameError:
        raise SystemExit("settings.py: --sync without FBS_PAYLOAD")
    try:
        req = json.loads(base64.b64decode(raw).decode("utf-8"))
        if not isinstance(req, dict):
            raise ValueError("not an object")
        out = {}
        for k, e in req.items():
            if k not in KEYS:
                raise ValueError("unknown key")
            out[k] = entry(e)
        return out
    except Exception as e:
        raise SystemExit("settings.py: bad payload (%s)" % type(e).__name__)


def read_file(p):
    try:
        with open(p, "rb") as f:
            data = f.read()
    except FileNotFoundError:
        return {}
    except OSError as e:
        raise SystemExit("settings.py: cannot read settings file: %s" % e.strerror)
    try:
        d = json.loads(data.decode("utf-8"))
        if not isinstance(d, dict):
            raise ValueError("not an object")
        for k in KEYS:
            if k in d:
                d[k] = entry(d[k])
        return d
    except Exception:
        raise SystemExit("settings.py: settings file is corrupt, left untouched")


def merge(cur, req, now):
    changed = False
    for k, r in req.items():
        t = r["t"]
        if t > now + DAY:
            t = now
        old = cur.get(k)
        if t == 0:
            if r["v"] == "" or old is not None:
                continue
        elif old is not None and t <= old["t"]:
            continue
        cur[k] = {"v": r["v"], "t": t}
        changed = True
    return changed


def write_file(p, d):
    tmp = "%s.tmp.%d" % (p, os.getpid())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(d, f, ensure_ascii=False, indent=1, sort_keys=True)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, p)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def sync():
    req = parse_request()
    p = path()
    try:
        d = os.path.dirname(p)
        if d:
            os.makedirs(d, mode=0o700, exist_ok=True)
        lock = os.open(p + ".lock", os.O_RDWR | os.O_CREAT, 0o600)
    except OSError as e:
        raise SystemExit("settings.py: cannot prepare settings directory: %s" % e.strerror)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        cur = read_file(p)
        if merge(cur, req, time.time()):
            try:
                write_file(p, cur)
            except OSError as e:
                raise SystemExit("settings.py: cannot write settings file: %s" % e.strerror)
    finally:
        os.close(lock)
    print(json.dumps({k: cur[k] for k in KEYS if k in cur}, ensure_ascii=False))


def main(argv):
    if argv == ["--sync"]:
        sync()
    else:
        raise SystemExit("usage: settings.py --sync")


main(sys.argv[1:])
