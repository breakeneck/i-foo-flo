# fm — self-hosted scrobble server

Single-user Last.fm replacement. Python 3.12+, standard library only.

## Env
- `FM_TOKEN` (required) bearer token for `/api/*`
- `FM_DB` (default `/data/fm.db`), `PORT` (default `8000`)
- `FM_USER` (default `breakeneck`), `FM_TZ` (default `Europe/Kiev`)

## Run
    FM_TOKEN=secret FM_DB=./fm.db python app.py
    docker build -t fm . && docker run -p 8000:8000 -v fm:/data -e FM_TOKEN=secret fm

## API (`Authorization: Bearer $FM_TOKEN`)
- `POST /api/scrobble` {artist,title,album,ts,duration} -> {ok,playcount} (idempotent on artist+title+ts)
- `POST /api/nowplaying` {artist,title,album,duration}
- `POST /api/love` {artist,title,loved}
- `GET /api/track?artist=&title=` -> {playcount,loved}
- `GET /api/stats` -> {tracks:[{artist,title,playcount,loved}]}
- `POST /api/import` {tracks:[{artist,title,album?,playcount?,loved?}]} -> {ok,imported}
- `GET /healthz` (no auth)

## Web (public, read-only; add `?embed=1` for chromeless)
`/`, `/recent`, `/loved`, `/artists`, `/albums`, `/tracks` (`?period=7d|30d|90d|365d|all`),
`/artist/<name>`, `/album/<artist>/<album>`, `/track/<artist>/<title>` (names URL-quoted, safe='').
Metadata from MusicBrainz / Wikidata / Wikipedia / ListenBrainz, cached in SQLite.
