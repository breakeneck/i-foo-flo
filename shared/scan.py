"""Library scanner: runs on the music server as `python3 - <root>` (fed via an SSH
heredoc) and prints one JSON object per audio file, with artist/title/album/folder
already derived from the path and overridden by embedded tags.  Stdlib only.
Single source of truth for both clients (desktop bundles it, Android ships it as asset).
"""
import os, sys, re, stat, struct, json
import os, sys, struct, json, subprocess

def synchsafe(b):
    return (b[0]<<21)|(b[1]<<14)|(b[2]<<7)|b[3]

def dec_text(body):
    if not body: return ""
    enc = body[0]
    try:
        if enc == 0: s = body[1:].decode("latin1")
        elif enc == 1: s = body[1:].decode("utf-16", errors="replace")
        elif enc == 2: s = body[1:].decode("utf-16-be", errors="replace")
        else: s = body[1:].decode("utf-8", errors="replace")
    except Exception:
        s = body[1:].decode("latin1", errors="replace")
    return s.strip("\x00").strip()

def uslt_text(body):
    # [enc][lang(3)][desc]\x00[text]  — some taggers store full LRC here
    if not body: return ""
    enc = body[0]
    rest = body[1:]
    try:
        rest2 = rest[3:]  # drop language code
        if enc in (1, 2):
            i = 0
            while i+1 < len(rest2):
                if rest2[i] == 0 and rest2[i+1] == 0: break
                i += 2
            txt = rest2[i+2:]
            return txt.decode("utf-16" if enc == 1 else "utf-16-be",
                              errors="replace").strip("\x00").strip()
        i = rest2.find(b"\x00")
        txt = rest2[i+1:] if i >= 0 else rest2
        return txt.decode("latin1" if enc == 0 else "utf-8",
                          errors="replace").strip("\x00").strip()
    except Exception:
        return dec_text(body)

def id3(path):
    with open(path, "rb") as fh:
        h = fh.read(10)
        if h[:3] != b"ID3": return None
        ver = h[3]; flags = h[5]
        size = synchsafe(h[6:10])
        data = fh.read(size)
    if ver >= 3 and (flags & 0x40):  # extended header
        eh = synchsafe(data[0:4]) if ver == 4 else struct.unpack(">I", data[0:4])[0]
        data = data[4+eh:]
    fidlen = 3 if ver == 2 else 4
    hdrlen = fidlen + (3 if ver == 2 else 6)
    out = {}
    p = 0
    while p + hdrlen <= len(data) and data[p] != 0:
        fid = data[p:p+fidlen].decode("latin1").rstrip("\x00")
        if ver >= 4: sz = synchsafe(data[p+4:p+8])
        elif ver == 3: sz = struct.unpack(">I", data[p+4:p+8])[0]
        else: sz = (data[p+3]<<16)|(data[p+4]<<8)|data[p+5]
        if sz == 0 or p+hdrlen+sz > len(data): break
        body = data[p+hdrlen:p+hdrlen+sz]
        if fid in ("TPE1","TP1") and "artist" not in out: out["artist"] = dec_text(body)
        elif fid in ("TIT2","TT2") and "title" not in out: out["title"] = dec_text(body)
        elif fid in ("TALB","TAL") and "album" not in out: out["album"] = dec_text(body)
        elif fid in ("TLEN","TLE") and "duration" not in out:
            try: out["duration"] = int(dec_text(body))//1000
            except Exception: pass
        elif fid in ("USLT","ULT") and "lyrics" not in out: out["lyrics"] = uslt_text(body)
        p += hdrlen + sz
    return out

def flac_tags(path):
    with open(path, "rb") as fh:
        if fh.read(4) != b"fLaC": return None
        out = {}
        while True:
            hb = fh.read(4)
            if len(hb) < 4: break
            btype = hb[0] & 0x7f; last = hb[0] & 0x80
            sz = int.from_bytes(hb[1:4], "big")   # FLAC block length is big-endian
            block = fh.read(sz)
            if btype == 4:  # VORBIS_COMMENT
                p = 0
                p += int.from_bytes(block[p:p+4], "little") + 4  # vendor
                n = int.from_bytes(block[p:p+4], "little"); p += 4
                for _ in range(n):
                    l = int.from_bytes(block[p:p+4], "little"); p += 4
                    c = block[p:p+l]; p += l
                    try: s = c.decode("utf-8")
                    except Exception: continue
                    if "=" not in s: continue
                    k, v = s.split("=", 1)
                    k = k.upper()
                    if k == "ARTIST" and "artist" not in out: out["artist"] = v
                    elif k == "TITLE" and "title" not in out: out["title"] = v
                    elif k == "ALBUM" and "album" not in out: out["album"] = v
                    elif k == "LENGTH" and "duration" not in out:
                        try: out["duration"] = int(v)//1000
                        except Exception: pass
                    elif k in ("LYRICS","UNSYNCEDLYRICS") and "lyrics" not in out: out["lyrics"] = v
            if last: break
        return out


# ---- naming rules (ported 1:1 from the former Swift scanRemote / cleanName) ----

# Swift CharacterSet.whitespaces: Unicode Zs + tab (NOT newlines)
_WS = "\t                　"

def wtrim(s):
    return s.strip(_WS)

# ICU \s = [\t\n\f\r\p{Z}]
_S = r"[\t\n\f\r    -     　]"
_CN_PREFIX = re.compile(r"^\d{1,4}" + _S + r"*-" + _S + r"*")
_CN_YEAR = re.compile(_S + r"*\(\d{4}\)" + _S + r"*$")
_GENERIC = re.compile(r"^(albums?|disc" + _S + r"*\d*|cd" + _S + r"*\d*|bonus.*)$", re.I)

def clean_name(s):
    m = _CN_PREFIX.search(s)
    if m: s = s[:m.start()] + s[m.end():]
    m = _CN_YEAR.search(s)
    if m: s = s[:m.start()] + s[m.end():]
    return wtrim(s)

def delete_path_ext(f):
    # NSString.deletingPathExtension for a bare file name
    i = f.rfind(".")
    if i <= 0 or i == len(f) - 1: return f
    if not f[:i].strip("."): return f  # "..mp3": NSString sees no extension
    return f[:i]

def is_numeric_part(p):
    # Swift: allSatisfy(isNumber) (true for empty) && count <= 4
    return all(c.isnumeric() for c in p) and len(p) <= 4

def parse_path(path, root):
    rel = path[len(root) + 1:] if path.startswith(root + "/") else path
    segs = [x for x in rel.split("/") if x]
    file = segs[-1] if segs else path
    parent = segs[-2] if len(segs) >= 2 else ""
    grandparent = segs[-3] if len(segs) >= 3 else ""
    base = delete_path_ext(file)
    artist, title = "", base
    if "," in base:
        i = base.index(",")
        artist = wtrim(base[:i]); title = wtrim(base[i + 1:])
    else:
        parts = base.split(" - ")
        if len(parts) >= 2 and is_numeric_part(parts[0]):
            if len(parts) >= 3:
                artist = parts[1]; title = " - ".join(parts[2:])
            else:
                title = parts[1]
        elif len(parts) >= 2:
            artist = parts[0]; title = " - ".join(parts[1:])
    title = clean_name(title)
    generic = _GENERIC.search(parent) is not None
    if not artist:
        if grandparent: artist = grandparent
        elif not generic: artist = parent
    album = ""
    if grandparent and not generic: album = clean_name(parent)
    folder = album if album else clean_name(parent)
    return artist, title, album, folder

# ---- walk + tags + cache ----

# Tag cache keyed by (mtime, size): reading headers of thousands of files on a
# cold HDD takes ~20 s; a stat walk + cache hit takes well under a second.
# Raw tags are cached (not the parsed result), so naming-rule changes keep the cache.
root = sys.argv[1]
try: sys.stdout.reconfigure(encoding="utf-8")
except Exception: pass
cache_dir = os.path.expanduser("~/.cache")
cache_path = os.path.join(cache_dir, "foobar-tags-v2.json")
old_path = os.path.join(cache_dir, "foobar-swift-tags.json")
cache = {}
for cp in (cache_path, old_path):
    if cp == old_path and os.path.exists(cache_path): break
    try:
        with open(cp, "r", encoding="utf-8") as fh: cache = json.load(fh)
        if not isinstance(cache, dict): cache = {}
        break
    except Exception:
        cache = {}
AUDIO = (".mp3", ".m4a", ".m4b", ".aac", ".alac", ".flac", ".wav", ".aiff", ".aif", ".caf")
TAGGED = (".mp3", ".m4a", ".aac", ".flac", ".wav")  # legacy quirk: only these get tags
fresh = {}
out = sys.stdout
# optional 2nd argument: walk only this subfolder (folder rescan); names are
# still derived relative to the library root, exactly as in a full scan
walk = sys.argv[2] if len(sys.argv) > 2 else root
for d, _, files in os.walk(walk):
    for name in files:
        low = name.lower()
        if not low.endswith(AUDIO): continue
        fp = os.path.join(d, name)
        try:
            st = os.lstat(fp)
            if not stat.S_ISREG(st.st_mode): continue
            fp.encode("utf-8")  # invalid UTF-8 names are skipped
        except (OSError, UnicodeEncodeError):
            continue
        t = None
        if low.endswith(TAGGED):
            key = fp
            sig = [int(st.st_mtime), st.st_size]
            c = cache.get(key)
            if c and c[0] == sig:
                t = c[1]
            else:
                try:
                    if low.endswith(".flac"):
                        t = flac_tags(fp)
                    if t is None:
                        t = id3(fp)
                except Exception:
                    t = None
                t = t or {}
            fresh[key] = [sig, t]
        artist, title, album, folder = parse_path(fp, root)
        rec = {"p": fp}
        if t is not None:
            a = wtrim(t.get("artist") or "") if isinstance(t.get("artist"), str) else ""
            ti = wtrim(t["title"]) if isinstance(t.get("title"), str) else ""
            al = wtrim(t["album"]) if isinstance(t.get("album"), str) else ""
            if a: artist = a
            if ti: title = ti
            if al: album = al
            dur = t.get("duration")
            dur = dur if isinstance(dur, int) and not isinstance(dur, bool) else 0
            lyr = t.get("lyrics")
            rec.update(artist=artist, title=title, album=album, folder=folder,
                       duration=dur, lyrics=lyr if isinstance(lyr, str) else "")
        else:
            rec.update(artist=artist, title=title, album=album, folder=folder, duration=0)
        try:
            out.write(json.dumps(rec, ensure_ascii=False) + "\n")
        except UnicodeEncodeError:
            continue
out.flush()
# keep entries outside the walked folder, replace the ones inside it
pfx = walk.rstrip("/") + "/"
merged = {k: v for k, v in cache.items() if not k.startswith(pfx)}
merged.update(fresh)
tmp = cache_path + ".tmp." + str(os.getpid())
try:
    os.makedirs(cache_dir, exist_ok=True)
    with open(tmp, "w", encoding="utf-8") as fh: json.dump(merged, fh, ensure_ascii=False)
    os.replace(tmp, cache_path)
except Exception:
    try: os.unlink(tmp)
    except Exception: pass
