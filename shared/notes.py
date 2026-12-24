"""AI notes of ONE song, on the music server. Stdlib only. The audio file is only ever
opened for reading: notes are never written into music files.

READ: `python3 - <path> [<artist> <title>]` (script fed on stdin) prints one JSON object
with whichever of INTERPRETATION, TRANSLATION, AI_CHAT, WORD_TRANSLATIONS exist. Sources:
the file's tags (old notes: MP3 ID3v2.2-2.4 TXXX, FLAC Vorbis comments; only the tag is
read) and, when artist and title are given, the notes database. A database row overrides
the tag of the same key; a row with empty text means "deleted" (the key is omitted even if
the tag has it). A file that cannot be read or has a corrupt tag exits 1 with a message on
stderr, unless the database has rows for the song: then they are printed, exit 0 (message
still on stderr). Formats without tags (m4a ...) work from the database alone. A missing
database is not created by a read and counts as "no rows"; an unreadable one exits 1.

WRITE: `python3 - --put` with the script on stdin, the payload prepended to it as one line
`FBS_PAYLOAD = "<base64 of a JSON list>"` (base64 has no quotes, newlines or heredoc
markers, and nothing goes on the command line). Items: {kind: tag key, artist, title, path,
text, created_at}. One transaction; an older created_at never replaces a newer row. Prints
{"ok": n}, n = items handled (stored, or already superseded by a newer row).

DATABASE: env FOOFLO_NOTES_DB, else ~/.local/share/fooflo/notes.db (dir mode 0700). Key =
(kind, artist, title); artist and title are compared NFC-normalised, trimmed and
case-folded (Cyrillic too), the normalised forms live in their own columns.
"""
import sys, os, json, struct, base64, sqlite3, unicodedata

class Corrupt(Exception):
    pass


KEYS = ("INTERPRETATION", "TRANSLATION", "AI_CHAT", "WORD_TRANSLATIONS")
MAX_TAG = 64 * 1024 * 1024


def synchsafe(b):
    return (b[0] << 21) | (b[1] << 14) | (b[2] << 7) | b[3]


def unsync(b):
    return b.replace(b"\xff\x00", b"\xff")


def decode(raw, enc):
    # one string, without its terminator
    try:
        if enc == 0:
            return raw.decode("latin1")
        if enc == 3:
            return raw.decode("utf-8", errors="replace")
        if enc == 2:
            return raw.decode("utf-16-be", errors="replace")
        if raw[:2] == b"\xff\xfe":
            return raw[2:].decode("utf-16-le", errors="replace")
        if raw[:2] == b"\xfe\xff":
            return raw[2:].decode("utf-16-be", errors="replace")
        return raw.decode("utf-16-le", errors="replace")  # no BOM: LE is what taggers write
    except Exception:
        return ""


def split_term(b, enc):
    # (first string, rest after its terminator); UTF-16 terminators are 2 aligned bytes
    if enc in (1, 2):
        i = 0
        while i + 1 < len(b):
            if b[i] == 0 and b[i + 1] == 0:
                return b[:i], b[i + 2:]
            i += 2
        return b, b""
    i = b.find(b"\x00")
    return (b, b"") if i < 0 else (b[:i], b[i + 1:])


def txxx(body):
    if not body:
        return None
    enc = body[0]
    if enc > 3:
        return None
    desc, rest = split_term(body[1:], enc)
    value, _ = split_term(rest, enc)  # v2.4 may hold several values: the first one
    return decode(desc, enc).strip("\x00").strip().upper(), decode(value, enc).strip("\x00")


def read_id3(fh, out):
    h = fh.read(10)
    if h[:3] != b"ID3":
        return
    if len(h) < 10:
        raise Corrupt("ID3 header is truncated")
    ver, flags = h[3], h[5]
    if ver not in (2, 3, 4):
        return
    size = synchsafe(h[6:10])
    if size > MAX_TAG:
        return
    data = fh.read(size)
    if len(data) < size:
        raise Corrupt("ID3 tag is truncated")
    if ver == 3 and flags & 0x80:
        data = unsync(data)  # v2.3: the whole tag is unsynchronised
    if ver >= 3 and flags & 0x40 and len(data) >= 4:  # extended header
        if ver == 4:
            eh = synchsafe(data[0:4])  # includes its own 4 bytes
        else:
            eh = struct.unpack(">I", data[0:4])[0] + 4
        data = data[eh:]
    fidlen = 3 if ver == 2 else 4
    hdrlen = 6 if ver == 2 else 10
    p = 0
    while p + hdrlen <= len(data) and data[p] != 0:
        fid = data[p:p + fidlen].decode("latin1")
        if ver == 4:
            sz = synchsafe(data[p + 4:p + 8])
        elif ver == 3:
            sz = struct.unpack(">I", data[p + 4:p + 8])[0]
        else:
            sz = (data[p + 3] << 16) | (data[p + 4] << 8) | data[p + 5]
        if p + hdrlen + sz > len(data):
            raise Corrupt("ID3 frame runs past the end of the tag")
        body = data[p + hdrlen:p + hdrlen + sz]
        fl = data[p + 8:p + 10] if ver >= 3 else b"\0\0"
        p += hdrlen + sz
        if fid not in ("TXXX", "TXX"):
            continue
        if ver == 4:
            f = fl[1]
            if f & 0x0C:  # compressed / encrypted
                continue
            if f & 0x40:  # grouping byte
                body = body[1:]
            if f & 0x01:  # data length indicator
                body = body[4:]
            if f & 0x02 or flags & 0x80:
                body = unsync(body)
        elif ver == 3:
            if fl[1] & 0xC0:  # compressed / encrypted
                continue
            if fl[1] & 0x20:  # grouping byte
                body = body[1:]
        r = txxx(body)
        if r and r[0] in KEYS and r[0] not in out:
            out[r[0]] = r[1]


def read_flac(fh, out):
    # the "fLaC" marker has been read already
    while True:
        hb = fh.read(4)
        if len(hb) < 4:
            raise Corrupt("FLAC ends before the comment block")
        btype, last = hb[0] & 0x7F, hb[0] & 0x80
        sz = int.from_bytes(hb[1:4], "big")
        if btype != 4:
            fh.seek(sz, 1)
        else:
            block = fh.read(sz)
            if len(block) < sz or len(block) < 8:
                raise Corrupt("FLAC comment block is truncated")
            p = 4 + int.from_bytes(block[0:4], "little")  # vendor
            n = int.from_bytes(block[p:p + 4], "little")
            p += 4
            for _ in range(n):
                ln = int.from_bytes(block[p:p + 4], "little")
                p += 4
                if p + ln > len(block):
                    raise Corrupt("FLAC comment runs past its block")
                c = block[p:p + ln]
                p += ln
                k, eq, v = c.decode("utf-8", errors="replace").partition("=")
                k = k.upper()
                if eq and k in KEYS and k not in out:
                    out[k] = v
            return
        if last:
            return


def read_tags(path):
    out = {}
    try:
        with open(path, "rb") as fh:
            head = fh.read(4)
            fh.seek(0)
            if head[:3] == b"ID3":
                h = fh.read(10)
                if path.lower().endswith(".flac"):
                    # FLAC with a leading ID3 tag: skip it, the comments follow
                    if len(h) < 10:
                        raise Corrupt("ID3 header is truncated")
                    fh.seek(10 + synchsafe(h[6:10]))
                    if fh.read(4) == b"fLaC":
                        read_flac(fh, out)
                else:
                    fh.seek(0)
                    read_id3(fh, out)
            elif head == b"fLaC":
                fh.read(4)
                read_flac(fh, out)
    except (OSError, Corrupt) as e:
        raise Corrupt(str(e))
    except Exception as e:  # struct/index errors on a damaged tag
        raise Corrupt("damaged tag: %r" % e)
    return out


def norm(s):
    s = unicodedata.normalize("NFC", s or "").strip()
    return unicodedata.normalize("NFC", s.casefold())


def db_path():
    return os.environ.get("FOOFLO_NOTES_DB") or os.path.join(
        os.path.expanduser("~"), ".local", "share", "fooflo", "notes.db")


SCHEMA = """CREATE TABLE IF NOT EXISTS notes(
    kind TEXT NOT NULL, nartist TEXT NOT NULL, ntitle TEXT NOT NULL,
    artist TEXT NOT NULL, title TEXT NOT NULL, path TEXT NOT NULL DEFAULT '',
    text TEXT NOT NULL, created_at REAL NOT NULL DEFAULT 0,
    PRIMARY KEY(kind, nartist, ntitle))"""


def db_rows(artist, title):
    """{kind: text} of the song's rows; empty text kept (= deleted). Never creates the DB."""
    p = db_path()
    if not os.path.exists(p):
        return {}
    try:
        con = sqlite3.connect("file:%s?mode=ro" % urllib_quote(p), uri=True, timeout=10)
        try:
            return {k: t for k, t in con.execute(
                "SELECT kind, text FROM notes WHERE nartist=? AND ntitle=?",
                (norm(artist), norm(title)))}
        finally:
            con.close()
    except sqlite3.OperationalError as e:
        if "no such table" in str(e):
            return {}
        raise SystemExit("notes.py: notes database unreadable: %s" % e)
    except sqlite3.Error as e:
        raise SystemExit("notes.py: notes database unreadable: %s" % e)


def urllib_quote(p):
    from urllib.parse import quote
    return quote(p, safe="/")


def read(path, artist, title):
    rows = db_rows(artist, title) if artist is not None else {}
    rows = {k: v for k, v in rows.items() if k in KEYS}
    try:
        out = read_tags(path)
    except Corrupt as e:
        if not rows:
            raise SystemExit("notes.py: %s" % e)
        sys.stderr.write("notes.py: %s (database notes used)\n" % e)
        out = {}
    for k, v in rows.items():
        if v.strip():
            out[k] = v
        else:
            out.pop(k, None)
    print(json.dumps(out, ensure_ascii=True))


def put():
    try:
        payload = FBS_PAYLOAD  # noqa: F821 - prepended to this script by the caller
    except NameError:
        raise SystemExit("notes.py: --put without FBS_PAYLOAD")
    try:
        items = json.loads(base64.b64decode(payload).decode("utf-8"))
        assert isinstance(items, list)
        rows = []
        for it in items:
            kind, artist, title = it["kind"], it["artist"], it["title"]
            text, created = it["text"], float(it.get("created_at") or 0)
            if kind not in KEYS or not all(isinstance(x, str) for x in (artist, title, text)):
                raise ValueError("bad item")
            if not norm(title):  # the artist may be unknown
                raise ValueError("empty title")
            rows.append((kind, norm(artist), norm(title), artist.strip(), title.strip(),
                         str(it.get("path") or ""), text, created))
    except Exception as e:
        raise SystemExit("notes.py: bad payload: %r" % e)
    p = db_path()
    try:
        d = os.path.dirname(p)
        if d:
            os.makedirs(d, mode=0o700, exist_ok=True)
        con = sqlite3.connect(p, timeout=30, isolation_level=None)
        try:
            con.execute("PRAGMA busy_timeout=30000")
            con.execute(SCHEMA)
            con.execute("BEGIN IMMEDIATE")
            try:
                for r in rows:
                    old = con.execute(
                        "SELECT created_at FROM notes WHERE kind=? AND nartist=? AND ntitle=?",
                        r[:3]).fetchone()
                    if old is not None and old[0] > r[7]:
                        continue
                    con.execute("INSERT OR REPLACE INTO notes(kind,nartist,ntitle,artist,title,"
                                "path,text,created_at) VALUES(?,?,?,?,?,?,?,?)", r)
                con.execute("COMMIT")
            except BaseException:
                con.execute("ROLLBACK")
                raise
        finally:
            con.close()
    except (sqlite3.Error, OSError) as e:
        raise SystemExit("notes.py: cannot write notes database: %s" % e)
    print(json.dumps({"ok": len(rows)}))


def main(argv):
    if argv[:1] == ["--put"]:
        put()
    elif len(argv) == 1:
        read(argv[0], None, None)
    elif len(argv) == 3:
        read(argv[0], argv[1], argv[2])
    else:
        raise SystemExit("usage: notes.py <path> [<artist> <title>] | --put")


main(sys.argv[1:])
