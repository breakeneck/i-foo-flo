"""Reads the AI notes of ONE audio file: runs on the music server as `python3 - <path>`
(fed via an SSH heredoc) and prints one JSON object with whichever of INTERPRETATION,
TRANSLATION, AI_CHAT, WORD_TRANSLATIONS the file's tags hold. READ ONLY, stdlib only.
MP3: ID3v2.2-2.4 TXXX frames. FLAC: Vorbis comments. Reads just the tag, not the audio.
A file with no tag or no notes prints {} and exits 0. A file that cannot be read (missing,
I/O error) or whose tag is corrupt/truncated prints a message on stderr and exits 1, so the
caller can tell "no notes" from "could not read" and keeps what it has cached.
"""
import sys, json, struct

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


def main(path):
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
        raise SystemExit("notes.py: %s" % e)
    except Exception as e:  # struct/index errors on a damaged tag
        raise SystemExit("notes.py: damaged tag: %r" % e)
    print(json.dumps(out, ensure_ascii=True))


main(sys.argv[1])
