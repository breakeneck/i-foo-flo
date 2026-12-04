"""External metadata (MusicBrainz, Wikidata, Wikipedia, ListenBrainz) with a SQLite-backed cache."""
import json
import threading
import time
import urllib.parse
import urllib.request

UA = "FmSelfHosted/1.0 ( personal scrobbler )"
OK_TTL = 30 * 86400
FAIL_TTL = 86400
TIMEOUT = 8

_get = None  # key -> (json_text, fetched_at) | None
_set = None  # (key, json_text, fetched_at)
_mb_lock = threading.Lock()
_mb_last = 0.0
_key_locks = {}
_key_locks_guard = threading.Lock()


def configure(get, set_):
    global _get, _set
    _get, _set = get, set_


def http_json(url, mb=False):
    global _mb_last
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "application/json"})
    if mb:
        with _mb_lock:  # serialise + >=1s spacing between MusicBrainz calls
            wait = 1.05 - (time.time() - _mb_last)
            if wait > 0:
                time.sleep(wait)
            try:
                with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
                    return json.loads(r.read().decode("utf-8"))
            finally:
                _mb_last = time.time()
    with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
        return json.loads(r.read().decode("utf-8"))


def mb_get(path, **params):
    params["fmt"] = "json"
    url = "https://musicbrainz.org/ws/2/" + path + "?" + urllib.parse.urlencode(params)
    try:
        return http_json(url, mb=True)
    except Exception:
        time.sleep(2)  # one retry (MusicBrainz answers 503 when throttled)
        return http_json(url, mb=True)


def cached(key, fn):
    """Return cached value for key or compute via fn(); failures/None cached 1 day."""
    now = int(time.time())
    row = _get(key)
    if row and now - row[1] < (OK_TTL if json.loads(row[0]).get("v") is not None else FAIL_TTL):
        return json.loads(row[0]).get("v")
    with _key_locks_guard:
        lk = _key_locks.setdefault(key, threading.Lock())
    with lk:
        row = _get(key)  # another thread may have filled it
        if row and now - row[1] < (OK_TTL if json.loads(row[0]).get("v") is not None else FAIL_TTL):
            return json.loads(row[0]).get("v")
        try:
            v = fn()
        except Exception as e:
            import sys
            print("meta fetch failed %s: %r" % (key, e), file=sys.stderr, flush=True)
            v = None
        _set(key, json.dumps({"v": v}, ensure_ascii=False), int(time.time()))
        return v


def _lq(s):
    return s.replace("\\", "\\\\").replace('"', '\\"')


# ---- Wikidata / Wikipedia -------------------------------------------------

def wikidata(qid):
    def f():
        d = http_json("https://www.wikidata.org/wiki/Special:EntityData/%s.json" % qid)
        e = d["entities"][qid]
        img = None
        try:
            img = e["claims"]["P18"][0]["mainsnak"]["datavalue"]["value"]
        except Exception:
            pass
        links = {k: v["title"] for k, v in e.get("sitelinks", {}).items() if k in ("ukwiki", "enwiki")}
        return {"image": img, "sitelinks": links}
    return cached("wd:" + qid, f)


def wiki_summary(lang, title):
    def f():
        t = urllib.parse.quote(title.replace(" ", "_"), safe="")
        d = http_json("https://%s.wikipedia.org/api/rest_v1/page/summary/%s" % (lang, t))
        ex = d.get("extract")
        if not ex:
            return None
        return {"lang": lang, "title": d.get("title", title), "extract": ex,
                "url": d.get("content_urls", {}).get("desktop", {}).get("page")
                or "https://%s.wikipedia.org/wiki/%s" % (lang, t)}
    return cached("wp:%s:%s" % (lang, title), f)


def _wiki_from_qid(qid):
    wd = wikidata(qid) if qid else None
    out = {"image": None, "wiki": None}
    if not wd:
        return out
    if wd.get("image"):
        out["image"] = "https://commons.wikimedia.org/wiki/Special:FilePath/%s?width=500" % urllib.parse.quote(wd["image"], safe="")
    for lang in ("uk", "en"):
        t = wd["sitelinks"].get(lang + "wiki")
        if t:
            s = wiki_summary(lang, t)
            if s:
                out["wiki"] = s
                break
    return out


def _qid_from_rels(rels):
    for r in rels or []:
        if r.get("type") == "wikidata":
            res = r.get("url", {}).get("resource", "")
            if "/Q" in res:
                return res.rsplit("/", 1)[1]
    return None


# ---- Artist ---------------------------------------------------------------

def artist_info(name):
    def f():
        d = mb_get("artist", query='artist:"%s"' % _lq(name), limit=5)
        arts = d.get("artists") or []
        if not arts or int(arts[0].get("score", 0)) < 70:
            return None
        mbid = arts[0]["id"]
        a = mb_get("artist/" + mbid, inc="url-rels+genres+tags")
        genres = sorted(a.get("genres") or [], key=lambda g: -g.get("count", 0))
        tags = sorted(a.get("tags") or [], key=lambda g: -g.get("count", 0))
        names = [g["name"] for g in (genres or tags)][:8]
        qid = _qid_from_rels(a.get("relations"))
        w = _wiki_from_qid(qid)
        return {"mbid": mbid, "name": a.get("name", name), "genres": names,
                "image": w["image"], "wiki": w["wiki"]}
    return cached("artist:" + name.lower(), f)


def discography(mbid):
    def f():
        out, offset = [], 0
        while offset < 300:
            d = mb_get("release-group", artist=mbid, type="album", limit=100, offset=offset)
            rgs = d.get("release-groups") or []
            for g in rgs:
                if g.get("secondary-types"):
                    continue  # skip live/compilation/etc.
                out.append({"mbid": g["id"], "title": g["title"], "year": (g.get("first-release-date") or "")[:4]})
            offset += 100
            if offset >= d.get("release-group-count", 0) or not rgs:
                break
        out.sort(key=lambda x: (x["year"] or "9999", x["title"]))
        return out
    return cached("disc:" + mbid, f)


def similar(mbid):
    def f():
        url = ("https://labs.api.listenbrainz.org/similar-artists/json?artist_mbids=%s&algorithm="
               "session_based_days_9000_session_300_contribution_5_threshold_15_limit_50_skip_30" % mbid)
        d = http_json(url)
        if isinstance(d, dict):
            d = d.get("data") or d.get("payload") or []
        return [x["name"] for x in d if x.get("name")][:12] or None
    return cached("sim:" + mbid, f)


# ---- Album ----------------------------------------------------------------

def album_info(artist, album):
    def f():
        q = 'releasegroup:"%s" AND artist:"%s"' % (_lq(album), _lq(artist))
        d = mb_get("release-group", query=q, limit=5)
        rgs = d.get("release-groups") or []
        if not rgs or int(rgs[0].get("score", 0)) < 70:
            return None
        rg0 = rgs[0]
        rg = mb_get("release-group/" + rg0["id"], inc="releases+url-rels")
        out = {"mbid": rg["id"], "title": rg.get("title", album),
               "year": (rg.get("first-release-date") or "")[:4], "tracks": [], "wiki": None}
        try:
            out["wiki"] = _wiki_from_qid(_qid_from_rels(rg.get("relations")))["wiki"]
        except Exception:
            pass
        rels = [r for r in rg.get("releases", []) if r.get("status") == "Official"] or rg.get("releases", [])
        rels.sort(key=lambda r: r.get("date") or "9999")
        if rels:
            try:
                r = mb_get("release/" + rels[0]["id"], inc="recordings")
                for m in r.get("media", []):
                    for t in m.get("tracks", []):
                        out["tracks"].append({"disc": m.get("position", 1), "n": t.get("position"),
                                              "title": t.get("title"), "length": (t.get("length") or 0) // 1000})
            except Exception:
                pass
        return out
    return cached("album:%s|%s" % (artist.lower(), album.lower()), f)
