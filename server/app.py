"""Self-hosted single-user scrobble server (stdlib only)."""
import hmac
import html
import json
import os
import sqlite3
import sys
import threading
import time
import traceback
import urllib.parse
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from zoneinfo import ZoneInfo

import meta

TOKEN = os.environ.get("FM_TOKEN", "")
DB_PATH = os.environ.get("FM_DB", "/data/fm.db")
PORT = int(os.environ.get("PORT", "8000"))
USER = os.environ.get("FM_USER", "breakeneck")
try:
    TZ = ZoneInfo(os.environ.get("FM_TZ", "Europe/Kiev"))
except Exception:
    TZ = timezone.utc

esc = html.escape
PAGE = 50

SCHEMA = """
CREATE TABLE IF NOT EXISTS scrobbles(
  id INTEGER PRIMARY KEY, artist TEXT COLLATE NOCASE, title TEXT COLLATE NOCASE,
  album TEXT COLLATE NOCASE, ts INTEGER, duration INTEGER, UNIQUE(artist,title,ts));
CREATE INDEX IF NOT EXISTS scrobbles_ts ON scrobbles(ts);
CREATE INDEX IF NOT EXISTS scrobbles_artist ON scrobbles(artist);
CREATE TABLE IF NOT EXISTS track_base(
  artist TEXT COLLATE NOCASE, title TEXT COLLATE NOCASE, album TEXT COLLATE NOCASE,
  playcount INTEGER, PRIMARY KEY(artist,title));
CREATE TABLE IF NOT EXISTS loves(
  artist TEXT COLLATE NOCASE, title TEXT COLLATE NOCASE, loved_at INTEGER, PRIMARY KEY(artist,title));
CREATE TABLE IF NOT EXISTS nowplaying(
  id INTEGER PRIMARY KEY CHECK(id=1), artist TEXT, title TEXT, album TEXT, duration INTEGER, started_at INTEGER);
CREATE TABLE IF NOT EXISTS meta_cache(key TEXT PRIMARY KEY, json TEXT, fetched_at INTEGER);
"""


def connect():
    c = sqlite3.connect(DB_PATH, timeout=30)
    c.row_factory = sqlite3.Row
    c.execute("PRAGMA busy_timeout=30000")
    return c


def init_db():
    d = os.path.dirname(DB_PATH)
    if d:
        os.makedirs(d, exist_ok=True)
    c = connect()
    c.execute("PRAGMA journal_mode=WAL")
    c.executescript(SCHEMA)
    c.commit()
    c.close()


def _cache_get(key):
    c = connect()
    try:
        r = c.execute("SELECT json, fetched_at FROM meta_cache WHERE key=?", (key,)).fetchone()
        return (r[0], r[1]) if r else None
    finally:
        c.close()


def _cache_set(key, js, ts):
    c = connect()
    try:
        c.execute("INSERT OR REPLACE INTO meta_cache VALUES(?,?,?)", (key, js, ts))
        c.commit()
    finally:
        c.close()


meta.configure(_cache_get, _cache_set)


# ---------------------------------------------------------------- queries

def playcount(c, artist, title):
    b = c.execute("SELECT playcount FROM track_base WHERE artist=? AND title=?", (artist, title)).fetchone()
    n = c.execute("SELECT count(*) FROM scrobbles WHERE artist=? AND title=?", (artist, title)).fetchone()[0]
    return (b[0] or 0 if b else 0) + n


def is_loved(c, artist, title):
    return c.execute("SELECT 1 FROM loves WHERE artist=? AND title=?", (artist, title)).fetchone() is not None


PERIODS = [("7d", 7, "7 днів"), ("30d", 30, "30 днів"), ("90d", 90, "90 днів"), ("365d", 365, "12 міс."), ("all", None, "Весь час")]


def cutoff_for(period):
    for k, d, _ in PERIODS:
        if k == period and d:
            return int(time.time()) - d * 86400
    return None


def top_artists(c, cutoff, limit, offset=0):
    if cutoff is None:
        sql = ("SELECT MAX(artist) a, SUM(n) n FROM (SELECT artist, playcount n FROM track_base "
               "UNION ALL SELECT artist, 1 FROM scrobbles) GROUP BY artist COLLATE NOCASE "
               "ORDER BY n DESC, a LIMIT ? OFFSET ?")
        return c.execute(sql, (limit, offset)).fetchall()
    return c.execute("SELECT MAX(artist) a, count(*) n FROM scrobbles WHERE ts>=? GROUP BY artist COLLATE NOCASE "
                     "ORDER BY n DESC, a LIMIT ? OFFSET ?", (cutoff, limit, offset)).fetchall()


def top_albums(c, cutoff, limit, offset=0):
    if cutoff is None:
        sql = ("SELECT MAX(artist) a, MAX(album) b, SUM(n) n FROM (SELECT artist, album, playcount n FROM track_base "
               "WHERE album<>'' UNION ALL SELECT artist, album, 1 FROM scrobbles WHERE album<>'') "
               "GROUP BY artist COLLATE NOCASE, album COLLATE NOCASE ORDER BY n DESC, b LIMIT ? OFFSET ?")
        return c.execute(sql, (limit, offset)).fetchall()
    return c.execute("SELECT MAX(artist) a, MAX(album) b, count(*) n FROM scrobbles WHERE ts>=? AND album<>'' "
                     "GROUP BY artist COLLATE NOCASE, album COLLATE NOCASE ORDER BY n DESC, b LIMIT ? OFFSET ?",
                     (cutoff, limit, offset)).fetchall()


def top_tracks(c, cutoff, limit, offset=0):
    if cutoff is None:
        sql = ("SELECT MAX(artist) a, MAX(title) t, SUM(n) n FROM (SELECT artist, title, playcount n FROM track_base "
               "UNION ALL SELECT artist, title, 1 FROM scrobbles) GROUP BY artist COLLATE NOCASE, title COLLATE NOCASE "
               "ORDER BY n DESC, t LIMIT ? OFFSET ?")
        return c.execute(sql, (limit, offset)).fetchall()
    return c.execute("SELECT MAX(artist) a, MAX(title) t, count(*) n FROM scrobbles WHERE ts>=? "
                     "GROUP BY artist COLLATE NOCASE, title COLLATE NOCASE ORDER BY n DESC, t LIMIT ? OFFSET ?",
                     (cutoff, limit, offset)).fetchall()


# ---------------------------------------------------------------- HTML

CSS = """
*{box-sizing:border-box}body{margin:0;background:#121212;color:#e6e6e6;font:15px/1.45 -apple-system,Segoe UI,Roboto,Helvetica,Arial,sans-serif}
a{color:#e6e6e6;text-decoration:none}a:hover{color:#fff;text-decoration:underline}
header.top{background:#000;border-bottom:3px solid #d51007;position:sticky;top:0;z-index:5}
header.top .in{max-width:1000px;margin:0 auto;padding:0 16px;display:flex;align-items:center;gap:20px;overflow-x:auto;white-space:nowrap}
header.top .logo{font-weight:800;color:#d51007;font-size:20px;padding:12px 0}
header.top a.n{padding:14px 0;color:#bbb;font-size:14px;text-transform:uppercase;letter-spacing:.5px}
header.top a.n.on{color:#fff;border-bottom:3px solid #d51007;margin-bottom:-3px}
main{max-width:1000px;margin:0 auto;padding:20px 16px 50px}
body.embed main{padding:8px 12px 24px}
h1{font-size:28px;margin:0 0 4px}h2{font-size:18px;margin:26px 0 10px;border-bottom:1px solid #2a2a2a;padding-bottom:6px;display:flex;justify-content:space-between;align-items:baseline;gap:10px}
h2 small{font-size:12px;font-weight:400;color:#888}
.card{background:#1b1b1b;border:1px solid #2a2a2a;border-radius:4px;padding:14px}
.hero{display:flex;gap:18px;align-items:flex-start;flex-wrap:wrap}
.hero img.big{width:220px;height:220px;object-fit:cover;border-radius:4px;background:#222}
.stats{display:flex;gap:26px;flex-wrap:wrap;margin-top:12px}
.stat b{display:block;font-size:24px;color:#fff}.stat span{font-size:12px;color:#999;text-transform:uppercase}
.muted{color:#888}.red{color:#d51007}.heart{color:#d51007}
.seg{display:flex;gap:6px;flex-wrap:wrap;margin:8px 0}
.seg a{padding:3px 10px;border:1px solid #333;border-radius:14px;font-size:13px;color:#bbb}
.seg a.on{background:#d51007;border-color:#d51007;color:#fff}
.row{display:grid;grid-template-columns:30px 40px 1fr minmax(60px,35%) 70px;gap:10px;align-items:center;padding:6px 8px;border-bottom:1px solid #222}
.row:hover{background:#1b1b1b}
.row .rk{color:#777;text-align:right;font-size:13px}
.row img{width:40px;height:40px;object-fit:cover;border-radius:2px;background:#222}
.row .nm{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.row .nm small{display:block;color:#888}
.bar{height:8px;background:#2a2a2a;border-radius:4px;overflow:hidden}.bar i{display:block;height:100%;background:#d51007}
.row .ct{text-align:right;color:#aaa;font-size:13px}
.lrow{display:grid;grid-template-columns:90px 1fr 1fr;gap:10px;padding:6px 8px;border-bottom:1px solid #222}
.lrow .t{color:#888;font-size:13px}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(130px,1fr));gap:12px}
.grid .it img{width:100%;aspect-ratio:1;object-fit:cover;background:#222;border-radius:3px;display:block}
.grid .it small{display:block;color:#888}
.tags a,.tags span{display:inline-block;background:#262626;border-radius:12px;padding:2px 10px;margin:0 4px 4px 0;font-size:13px}
.pager{display:flex;gap:12px;justify-content:center;margin:16px 0}
.np{border-left:3px solid #d51007}
@media(max-width:600px){.row{grid-template-columns:24px 36px 1fr 56px}.row .bar{display:none}.lrow{grid-template-columns:1fr}.hero img.big{width:100%;height:auto;aspect-ratio:1}}
"""

NAV = [("/", "Профіль"), ("/recent", "Історія"), ("/loved", "Улюблені"), ("/artists", "Виконавці"),
       ("/albums", "Альбоми"), ("/tracks", "Треки")]
PLACEHOLDER = ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><rect width="100" height="100" fill="#262626"/>'
               '<circle cx="50" cy="50" r="22" fill="none" stroke="#444" stroke-width="5"/>'
               '<circle cx="50" cy="50" r="5" fill="#444"/></svg>')


def q1(url):
    return urllib.parse.quote(url, safe="")


class Ctx:
    def __init__(self, embed):
        self.embed = embed

    def u(self, path, **params):
        params = {k: v for k, v in params.items() if v not in (None, "")}
        if self.embed:
            params["embed"] = "1"
        return path + ("?" + urllib.parse.urlencode(params) if params else "")

    def artist(self, a):
        return self.u("/artist/" + q1(a))

    def album(self, a, b):
        return self.u("/album/%s/%s" % (q1(a), q1(b)))

    def track(self, a, t):
        return self.u("/track/%s/%s" % (q1(a), q1(t)))

    def alink(self, a):
        return '<a href="%s">%s</a>' % (esc(self.artist(a)), esc(a))

    def blink(self, a, b):
        return '<a href="%s">%s</a>' % (esc(self.album(a, b)), esc(b))

    def tlink(self, a, t):
        return '<a href="%s">%s</a>' % (esc(self.track(a, t)), esc(t))


def render(ctx, title, body, active=None):
    nav = ""
    if not ctx.embed:
        links = "".join('<a class="n%s" href="%s">%s</a>' % (" on" if p == active else "", esc(ctx.u(p)), n) for p, n in NAV)
        nav = '<header class="top"><div class="in"><span class="logo">fm</span>%s</div></header>' % links
    return ('<!DOCTYPE html><html lang="uk"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">'
            '<title>%s</title><style>%s</style></head><body class="%s">%s<main>%s</main></body></html>'
            % (esc(title), CSS, "embed" if ctx.embed else "", nav, body))


def fmt_ts(ts):
    return datetime.fromtimestamp(ts, TZ).strftime("%d.%m.%Y %H:%M")


def fmt_date(ts):
    return datetime.fromtimestamp(ts, TZ).strftime("%d.%m.%Y")


def seg(ctx, path, period, extra=None):
    out = '<div class="seg">'
    for k, _, label in PERIODS:
        out += '<a class="%s" href="%s">%s</a>' % ("on" if k == period else "", esc(ctx.u(path, period=k, **(extra or {}))), label)
    return out + "</div>"


def img_artist(ctx, a):
    return "/img/artist/" + q1(a)


def img_album(a, b):
    return "/img/album/%s/%s" % (q1(a), q1(b))


def rows(items, start=1):
    """items: list of (img_url|None, title_html, sub_html, count)."""
    mx = max([i[3] for i in items] or [1]) or 1
    out = ""
    for n, (img, t, sub, cnt) in enumerate(items, start):
        im = '<img loading="lazy" src="%s" alt="" onerror="this.style.visibility=\'hidden\'">' % esc(img) if img else "<span></span>"
        out += ('<div class="row"><span class="rk">%d</span>%s<div class="nm">%s%s</div><div class="bar"><i style="width:%d%%"></i></div>'
                '<span class="ct">%d</span></div>' % (n, im, t, "<small>%s</small>" % sub if sub else "", max(2, cnt * 100 // mx), cnt))
    return out or '<p class="muted">Поки порожньо.</p>'


def pager(ctx, path, page, has_next, **params):
    out = '<div class="pager">'
    if page > 1:
        out += '<a href="%s">← Назад</a>' % esc(ctx.u(path, page=page - 1, **params))
    out += '<span class="muted">Сторінка %d</span>' % page
    if has_next:
        out += '<a href="%s">Далі →</a>' % esc(ctx.u(path, page=page + 1, **params))
    return out + "</div>"


def artist_rows(ctx, rs, start=1):
    return rows([(img_artist(ctx, r["a"]), ctx.alink(r["a"]), "", r["n"]) for r in rs], start)


def album_rows(ctx, rs, start=1):
    return rows([(img_album(r["a"], r["b"]), ctx.blink(r["a"], r["b"]), ctx.alink(r["a"]), r["n"]) for r in rs], start)


def track_rows(ctx, c, rs, start=1):
    return rows([(img_artist(ctx, r["a"]), ctx.tlink(r["a"], r["t"]) + (' <span class="heart">♥</span>' if is_loved(c, r["a"], r["t"]) else ""),
                  ctx.alink(r["a"]), r["n"]) for r in rs], start)


def nowplaying(c):
    r = c.execute("SELECT * FROM nowplaying WHERE id=1").fetchone()
    if r and r["started_at"] + max(r["duration"] or 0, 600) > time.time():
        return r
    return None


# ---------------------------------------------------------------- pages

def page_profile(ctx, c, q):
    period = q.get("period", "all")
    cut = cutoff_for(period)
    plays = (c.execute("SELECT COALESCE(SUM(playcount),0) FROM track_base").fetchone()[0]
             + c.execute("SELECT count(*) FROM scrobbles").fetchone()[0])
    arts = c.execute("SELECT count(*) FROM (SELECT artist FROM track_base UNION SELECT artist FROM scrobbles)").fetchone()[0]
    loved = c.execute("SELECT count(*) FROM loves").fetchone()[0]
    since = c.execute("SELECT MIN(ts) FROM scrobbles").fetchone()[0]
    b = ('<h1>%s</h1><div class="stats"><div class="stat"><b>%d</b><span>Скроблів</span></div>'
         '<div class="stat"><b>%d</b><span>Виконавців</span></div><div class="stat"><b>%d</b><span>Улюблених</span></div>'
         '<div class="stat"><b>%s</b><span>Скробл з</span></div></div>'
         % (esc(USER), plays, arts, loved, fmt_date(since) if since else "—"))
    np = nowplaying(c)
    if np:
        b += ('<h2>Зараз грає</h2><div class="card np">%s — %s%s</div>'
              % (ctx.alink(np["artist"]), ctx.tlink(np["artist"], np["title"]),
                 (' <span class="muted">· %s</span>' % esc(np["album"])) if np["album"] else ""))
    b += '<h2>Останні треки <small><a href="%s">усі →</a></small></h2>' % esc(ctx.u("/recent"))
    b += recent_rows(ctx, c, 10, 0)
    b += "<h2>Період</h2>" + seg(ctx, "/", period)
    b += '<h2>Топ виконавців <small><a href="%s">усі →</a></small></h2>' % esc(ctx.u("/artists", period=period)) + artist_rows(ctx, top_artists(c, cut, 10))
    b += '<h2>Топ альбомів <small><a href="%s">усі →</a></small></h2>' % esc(ctx.u("/albums", period=period)) + album_rows(ctx, top_albums(c, cut, 10))
    b += '<h2>Топ треків <small><a href="%s">усі →</a></small></h2>' % esc(ctx.u("/tracks", period=period)) + track_rows(ctx, c, top_tracks(c, cut, 10))
    return render(ctx, USER, b, "/")


def recent_rows(ctx, c, limit, offset):
    rs = c.execute("SELECT s.artist, s.title, s.ts, EXISTS(SELECT 1 FROM loves l WHERE l.artist=s.artist AND l.title=s.title) lv "
                   "FROM scrobbles s ORDER BY s.ts DESC LIMIT ? OFFSET ?", (limit + 1, offset)).fetchall()
    out = "".join('<div class="lrow"><span class="t">%s</span><span>%s%s</span><span>%s</span></div>'
                  % (fmt_ts(r["ts"]), ctx.tlink(r["artist"], r["title"]), ' <span class="heart">♥</span>' if r["lv"] else "",
                     ctx.alink(r["artist"])) for r in rs[:limit])
    return (out or '<p class="muted">Поки порожньо.</p>') + ("<!--more-->" if len(rs) > limit else "")


def page_recent(ctx, c, q):
    page = max(1, int(q.get("page", "1") or 1))
    body = recent_rows(ctx, c, PAGE, (page - 1) * PAGE)
    more = "<!--more-->" in body
    return render(ctx, "Історія", "<h1>Історія</h1>" + body.replace("<!--more-->", "") + pager(ctx, "/recent", page, more), "/recent")


def page_loved(ctx, c, q):
    page = max(1, int(q.get("page", "1") or 1))
    rs = c.execute("SELECT artist, title, loved_at FROM loves ORDER BY loved_at DESC LIMIT ? OFFSET ?", (PAGE + 1, (page - 1) * PAGE)).fetchall()
    out = "".join('<div class="lrow"><span class="t">%s</span><span>%s <span class="heart">♥</span></span><span>%s</span></div>'
                  % (fmt_date(r["loved_at"]) if r["loved_at"] else "", ctx.tlink(r["artist"], r["title"]), ctx.alink(r["artist"])) for r in rs[:PAGE])
    return render(ctx, "Улюблені", "<h1>Улюблені</h1>" + (out or '<p class="muted">Поки порожньо.</p>') + pager(ctx, "/loved", page, len(rs) > PAGE), "/loved")


def library(kind):
    def f(ctx, c, q):
        period = q.get("period", "all")
        page = max(1, int(q.get("page", "1") or 1))
        off = (page - 1) * PAGE
        cut = cutoff_for(period)
        if kind == "artists":
            rs = top_artists(c, cut, PAGE + 1, off)
            body, title = artist_rows(ctx, rs[:PAGE], off + 1), "Виконавці"
        elif kind == "albums":
            rs = top_albums(c, cut, PAGE + 1, off)
            body, title = album_rows(ctx, rs[:PAGE], off + 1), "Альбоми"
        else:
            rs = top_tracks(c, cut, PAGE + 1, off)
            body, title = track_rows(ctx, c, rs[:PAGE], off + 1), "Треки"
        path = "/" + kind
        return render(ctx, title, "<h1>%s</h1>%s%s%s" % (title, seg(ctx, path, period), body, pager(ctx, path, page, len(rs) > PAGE, period=period)), path)
    return f


def ext_link(url, label):
    return '<a class="red" href="%s" target="_blank" rel="noopener">%s</a>' % (esc(url), esc(label))


def wiki_block(w):
    if not w:
        return ""
    ex = w["extract"]
    if len(ex) > 900:
        ex = ex[:900].rsplit(" ", 1)[0] + "…"
    return '<div class="card"><p style="margin:0">%s</p><p style="margin:8px 0 0">%s</p></div>' % (esc(ex), ext_link(w["url"], "читати далі"))


def page_artist(ctx, c, q, name):
    row = c.execute("SELECT MAX(artist) FROM (SELECT artist FROM track_base UNION SELECT artist FROM scrobbles UNION SELECT artist FROM loves) WHERE artist=?", (name,)).fetchone()
    disp = row[0] or name
    base = c.execute("SELECT COALESCE(SUM(playcount),0) FROM track_base WHERE artist=?", (name,)).fetchone()[0]
    sc = c.execute("SELECT count(*), MIN(ts), MAX(ts) FROM scrobbles WHERE artist=?", (name,)).fetchone()
    info = None
    try:
        info = meta.artist_info(name)
    except Exception:
        pass
    img = ('<img class="big" src="%s" alt="">' % esc(img_artist(ctx, name)))
    st = ('<div class="stats"><div class="stat"><b>%d</b><span>Мої скроблі</span></div>'
          '<div class="stat"><b>%s</b><span>Перше прослуховування</span></div><div class="stat"><b>%s</b><span>Останнє</span></div></div>'
          % (base + sc[0], fmt_date(sc[1]) if sc[1] else "—", fmt_date(sc[2]) if sc[2] else "—"))
    genres = ""
    if info and info.get("genres"):
        genres = '<div class="tags" style="margin-top:12px">%s</div>' % "".join("<span>%s</span>" % esc(g) for g in info["genres"])
    links = [ext_link("https://www.last.fm/music/" + urllib.parse.quote(name, safe=""), "Last.fm")]
    if info:
        links.insert(0, ext_link("https://musicbrainz.org/artist/" + info["mbid"], "MusicBrainz"))
        if info.get("wiki"):
            links.insert(1, ext_link(info["wiki"]["url"], "Wikipedia"))
    b = ('<div class="hero">%s<div style="flex:1;min-width:240px"><h1>%s</h1>%s%s<p style="margin-top:12px">%s</p></div></div>'
         % (img, esc(disp), st, genres, " · ".join(links)))
    if info and info.get("wiki"):
        b += "<h2>Про виконавця</h2>" + wiki_block(info["wiki"])
    tr = c.execute("SELECT MAX(title) t, SUM(n) n FROM (SELECT title, playcount n FROM track_base WHERE artist=? UNION ALL "
                   "SELECT title, 1 FROM scrobbles WHERE artist=?) GROUP BY title COLLATE NOCASE ORDER BY n DESC LIMIT 15", (name, name)).fetchall()
    b += "<h2>Мої топ треки</h2>" + rows([(None, ctx.tlink(disp, r["t"]) + (' <span class="heart">♥</span>' if is_loved(c, name, r["t"]) else ""), "", r["n"]) for r in tr])
    al = c.execute("SELECT MAX(album) b, SUM(n) n FROM (SELECT album, playcount n FROM track_base WHERE artist=? AND album<>'' UNION ALL "
                   "SELECT album, 1 FROM scrobbles WHERE artist=? AND album<>'') GROUP BY album COLLATE NOCASE ORDER BY n DESC LIMIT 12", (name, name)).fetchall()
    if al:
        b += "<h2>Мої альбоми</h2>" + rows([(img_album(disp, r["b"]), ctx.blink(disp, r["b"]), "", r["n"]) for r in al])
    if info:
        try:
            disc = meta.discography(info["mbid"])
        except Exception:
            disc = None
        if disc:
            b += "<h2>Дискографія</h2><div class=\"grid\">" + "".join(
                '<div class="it"><a href="%s"><img loading="lazy" src="https://coverartarchive.org/release-group/%s/front-250" alt="" '
                'onerror="this.src=\'/img/placeholder.svg\';this.onerror=null"></a><a href="%s">%s</a><small>%s</small></div>'
                % (esc(ctx.album(disp, d["title"])), d["mbid"], esc(ctx.album(disp, d["title"])), esc(d["title"]), esc(d["year"])) for d in disc) + "</div>"
        try:
            sim = meta.similar(info["mbid"])
        except Exception:
            sim = None
        if sim:
            b += '<h2>Схожі виконавці</h2><div class="tags">%s</div>' % "".join(
                '<a href="%s">%s</a>' % (esc(ctx.artist(s)), esc(s)) for s in sim)
    return render(ctx, disp, b, "/artists")


def page_album(ctx, c, q, artist, album):
    mine = c.execute("SELECT MAX(title) t, SUM(n) n FROM (SELECT title, playcount n FROM track_base WHERE artist=? AND album=? UNION ALL "
                     "SELECT title, 1 FROM scrobbles WHERE artist=? AND album=?) GROUP BY title COLLATE NOCASE ORDER BY n DESC",
                     (artist, album, artist, album)).fetchall()
    allt = {r["t"].lower(): r["n"] for r in c.execute(
        "SELECT MAX(title) t, SUM(n) n FROM (SELECT title, playcount n FROM track_base WHERE artist=? UNION ALL SELECT title, 1 FROM scrobbles WHERE artist=?) "
        "GROUP BY title COLLATE NOCASE", (artist, artist)).fetchall()}
    info = None
    try:
        info = meta.album_info(artist, album)
    except Exception:
        pass
    total = sum(r["n"] for r in mine)
    cover = ("https://coverartarchive.org/release-group/%s/front-500" % info["mbid"]) if info else "/img/placeholder.svg"
    b = ('<div class="hero"><img class="big" src="%s" alt="" onerror="this.src=\'/img/placeholder.svg\';this.onerror=null">'
         '<div style="flex:1;min-width:240px"><h1>%s</h1><div>%s</div><div class="stats"><div class="stat"><b>%d</b><span>Мої скроблі</span></div>'
         '<div class="stat"><b>%s</b><span>Рік</span></div></div><p>%s</p></div></div>'
         % (esc(cover), esc(album), ctx.alink(artist), total, esc(info["year"]) if info and info["year"] else "—",
            " · ".join(([ext_link("https://musicbrainz.org/release-group/" + info["mbid"], "MusicBrainz")] if info else [])
                       + ([ext_link(info["wiki"]["url"], "Wikipedia")] if info and info.get("wiki") else [])
                       + [ext_link("https://www.last.fm/music/%s/%s" % (urllib.parse.quote(artist, safe=""), urllib.parse.quote(album, safe="")), "Last.fm")])))
    if info and info.get("wiki"):
        b += "<h2>Про альбом</h2>" + wiki_block(info["wiki"])
    if info and info["tracks"]:
        items = []
        for t in info["tracks"]:
            n = allt.get((t["title"] or "").lower(), 0)
            items.append((None, "%s. %s%s" % (t["n"], ctx.tlink(artist, t["title"]), ' <span class="heart">♥</span>' if is_loved(c, artist, t["title"]) else ""), "", n))
        b += "<h2>Треклист</h2>" + rows(items, 1)
    else:
        b += "<h2>Треки</h2>" + rows([(None, ctx.tlink(artist, r["t"]) + (' <span class="heart">♥</span>' if is_loved(c, artist, r["t"]) else ""), "", r["n"]) for r in mine])
    return render(ctx, album, b, "/albums")


def page_track(ctx, c, q, artist, title):
    r = c.execute("SELECT MAX(artist) a, MAX(title) t FROM (SELECT artist,title FROM track_base UNION SELECT artist,title FROM scrobbles "
                  "UNION SELECT artist,title FROM loves) WHERE artist=? AND title=?", (artist, title)).fetchone()
    da, dt = (r["a"] or artist), (r["t"] or title)
    pc = playcount(c, artist, title)
    sc = c.execute("SELECT MIN(ts) f, MAX(ts) l FROM scrobbles WHERE artist=? AND title=?", (artist, title)).fetchone()
    alb = c.execute("SELECT album FROM scrobbles WHERE artist=? AND title=? AND album<>'' ORDER BY ts DESC LIMIT 1", (artist, title)).fetchone() \
        or c.execute("SELECT album FROM track_base WHERE artist=? AND title=? AND album<>''", (artist, title)).fetchone()
    dates = c.execute("SELECT ts FROM scrobbles WHERE artist=? AND title=? ORDER BY ts DESC LIMIT 200", (artist, title)).fetchall()
    b = ('<h1>%s%s</h1><div>%s%s</div><div class="stats"><div class="stat"><b>%d</b><span>Мої скроблі</span></div>'
         '<div class="stat"><b>%s</b><span>Перше</span></div><div class="stat"><b>%s</b><span>Останнє</span></div></div>'
         % (esc(dt), ' <span class="heart">♥</span>' if is_loved(c, artist, title) else "", ctx.alink(da),
            (" · " + ctx.blink(da, alb[0])) if alb else "", pc, fmt_date(sc["f"]) if sc["f"] else "—", fmt_date(sc["l"]) if sc["l"] else "—"))
    b += "<h2>Прослуховування</h2>" + ("".join('<div class="lrow"><span class="t">%s</span></div>' % fmt_ts(d["ts"]) for d in dates)
                                         or '<p class="muted">Немає записів з часом.</p>')
    return render(ctx, "%s — %s" % (da, dt), b)


def img_redirect(kind, parts):
    """Resolve an image URL lazily (cached) and return a redirect target."""
    try:
        if kind == "artist":
            info = meta.artist_info(parts[0])
            if info and info.get("image"):
                return info["image"]
        elif kind == "album":
            info = meta.album_info(parts[0], parts[1])
            if info:
                return "https://coverartarchive.org/release-group/%s/front-250" % info["mbid"]
    except Exception:
        pass
    return "/img/placeholder.svg"


# ---------------------------------------------------------------- HTTP

class H(BaseHTTPRequestHandler):
    server_version = "fm/1.0"

    def log_message(self, fmt, *a):
        sys.stderr.write("%s %s\n" % (self.address_string(), fmt % a))

    def send(self, code, body, ctype="text/html; charset=utf-8", headers=None):
        data = body if isinstance(body, bytes) else body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def js(self, code, obj):
        self.send(code, json.dumps(obj, ensure_ascii=False), "application/json; charset=utf-8")

    def authed(self):
        h = self.headers.get("Authorization", "")
        return bool(TOKEN) and h.startswith("Bearer ") and hmac.compare_digest(h[7:].strip().encode(), TOKEN.encode())

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        self.route("GET")

    def do_POST(self):
        self.route("POST")

    def route(self, method):
        u = urllib.parse.urlsplit(self.path)
        path = u.path
        q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query, keep_blank_values=True).items()}
        try:
            if path == "/healthz":
                return self.send(200, "ok", "text/plain")
            if path.startswith("/api/"):
                if not self.authed():
                    return self.js(401, {"ok": False, "error": "unauthorized"})
                body = {}
                if method == "POST":
                    n = int(self.headers.get("Content-Length") or 0)
                    try:
                        body = json.loads(self.rfile.read(n).decode("utf-8") or "{}")
                        if not isinstance(body, dict):
                            raise ValueError
                    except ValueError:
                        return self.js(400, {"ok": False, "error": "bad json"})
                return self.api(method, path, q, body)
            if method != "GET" and self.command != "HEAD":
                return self.js(405, {"error": "method not allowed"})
            if path == "/img/placeholder.svg":
                return self.send(200, PLACEHOLDER, "image/svg+xml", {"Cache-Control": "public, max-age=86400"})
            if path.startswith("/img/"):
                parts = [urllib.parse.unquote(p) for p in path[5:].split("/")]
                kind = parts[0]
                if (kind == "artist" and len(parts) == 2) or (kind == "album" and len(parts) == 3):
                    target = img_redirect(kind, parts[1:])
                    ok = target != "/img/placeholder.svg"
                    return self.send(302, "", "text/plain", {"Location": target, "Cache-Control": "public, max-age=%d" % (86400 if ok else 300)})
                return self.send(404, "not found", "text/plain")
            ctx = Ctx(q.get("embed") == "1")
            c = connect()
            try:
                out = self.page(ctx, c, path, q)
            finally:
                c.close()
            if out is None:
                return self.send(404, render(ctx, "404", "<h1>Не знайдено</h1>"))
            return self.send(200, out)
        except Exception:
            traceback.print_exc()
            try:
                self.send(500, render(Ctx(False), "Помилка", "<h1>Помилка сервера</h1>"))
            except Exception:
                pass

    def page(self, ctx, c, path, q):
        if path == "/":
            return page_profile(ctx, c, q)
        if path == "/recent":
            return page_recent(ctx, c, q)
        if path == "/loved":
            return page_loved(ctx, c, q)
        if path in ("/artists", "/albums", "/tracks"):
            return library(path[1:])(ctx, c, q)
        if path.startswith("/artist/"):
            return page_artist(ctx, c, q, urllib.parse.unquote(path[8:]))
        for pre, fn in (("/album/", page_album), ("/track/", page_track)):
            if path.startswith(pre):
                parts = path[len(pre):].split("/")
                if len(parts) == 2:
                    return fn(ctx, c, q, urllib.parse.unquote(parts[0]), urllib.parse.unquote(parts[1]))
        return None

    def api(self, method, path, q, b):
        c = connect()
        try:
            now = int(time.time())
            if method == "POST" and path == "/api/scrobble":
                a, t = str(b.get("artist") or "").strip(), str(b.get("title") or "").strip()
                if not a or not t:
                    return self.js(400, {"ok": False, "error": "artist and title required"})
                ts = int(b.get("ts") or now)
                c.execute("INSERT OR IGNORE INTO scrobbles(artist,title,album,ts,duration) VALUES(?,?,?,?,?)",
                          (a, t, str(b.get("album") or ""), ts, int(b.get("duration") or 0)))
                c.commit()
                return self.js(200, {"ok": True, "playcount": playcount(c, a, t)})
            if method == "POST" and path == "/api/nowplaying":
                a, t = str(b.get("artist") or "").strip(), str(b.get("title") or "").strip()
                if not a or not t:
                    return self.js(400, {"ok": False, "error": "artist and title required"})
                c.execute("INSERT OR REPLACE INTO nowplaying VALUES(1,?,?,?,?,?)",
                          (a, t, str(b.get("album") or ""), int(b.get("duration") or 0), now))
                c.commit()
                return self.js(200, {"ok": True})
            if method == "POST" and path == "/api/love":
                a, t = str(b.get("artist") or "").strip(), str(b.get("title") or "").strip()
                if not a or not t:
                    return self.js(400, {"ok": False, "error": "artist and title required"})
                if b.get("loved"):
                    c.execute("INSERT OR IGNORE INTO loves VALUES(?,?,?)", (a, t, now))
                else:
                    c.execute("DELETE FROM loves WHERE artist=? AND title=?", (a, t))
                c.commit()
                return self.js(200, {"ok": True})
            if method == "GET" and path == "/api/track":
                a, t = q.get("artist", ""), q.get("title", "")
                return self.js(200, {"playcount": playcount(c, a, t), "loved": is_loved(c, a, t)})
            if method == "GET" and path == "/api/stats":
                rs = c.execute(
                    "SELECT k.artist, k.title, "
                    "COALESCE((SELECT playcount FROM track_base b WHERE b.artist=k.artist AND b.title=k.title),0)"
                    "+(SELECT count(*) FROM scrobbles s WHERE s.artist=k.artist AND s.title=k.title) pc, "
                    "EXISTS(SELECT 1 FROM loves l WHERE l.artist=k.artist AND l.title=k.title) lv "
                    "FROM (SELECT artist,title FROM track_base UNION SELECT artist,title FROM scrobbles "
                    "UNION SELECT artist,title FROM loves) k").fetchall()
                return self.js(200, {"tracks": [{"artist": r[0], "title": r[1], "playcount": r[2], "loved": bool(r[3])} for r in rs]})
            if method == "POST" and path == "/api/import":
                tracks = b.get("tracks")
                if not isinstance(tracks, list):
                    return self.js(400, {"ok": False, "error": "tracks required"})
                n = 0
                c.execute("BEGIN")
                for t in tracks:
                    if not isinstance(t, dict):
                        continue
                    a, ti = str(t.get("artist") or "").strip(), str(t.get("title") or "").strip()
                    if not a or not ti:
                        continue
                    alb = str(t.get("album") or "")
                    pc = t.get("playcount")
                    if isinstance(pc, (int, float)) and not isinstance(pc, bool) and pc >= 0:
                        c.execute("INSERT INTO track_base(artist,title,album,playcount) VALUES(?,?,?,?) ON CONFLICT(artist,title) DO UPDATE "
                                  "SET playcount=MAX(playcount, excluded.playcount), album=CASE WHEN excluded.album<>'' THEN excluded.album ELSE album END",
                                  (a, ti, alb, int(pc)))
                    elif alb:
                        c.execute("UPDATE track_base SET album=? WHERE artist=? AND title=?", (alb, a, ti))
                    if t.get("loved") is True:
                        c.execute("INSERT OR IGNORE INTO loves VALUES(?,?,?)", (a, ti, now))
                    n += 1
                c.commit()
                return self.js(200, {"ok": True, "imported": n})
            return self.js(404, {"ok": False, "error": "not found"})
        finally:
            c.close()


def main():
    if not TOKEN:
        sys.exit("FM_TOKEN is required")
    init_db()
    srv = ThreadingHTTPServer(("0.0.0.0", PORT), H)
    srv.daemon_threads = True
    print("listening on :%d" % PORT, flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
