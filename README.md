# FooFlo Desktop (i-foo-flo)

Нативний macOS-плеєр на Swift + AppKit + AVPlayer — заміна PyQt+VLC версії
(`~/dev/foobar-qt`). ~40 MB RAM замість ~220 MB.

## Збірка

```bash
./build.sh        # → "FooFlo Desktop.app" (підписаний "FooBar Dev Code Signing")
open "FooFlo Desktop.app"
```

Вимоги: macOS 14+, Swift toolchain (Xcode CLI). Жодних зовнішніх залежностей.

## Можливості

- Бібліотека: локальні теки + SFTP через `ssh` (find по серверу), статус SSH
  у нижній панелі з реконектом одним кліком
- Стрімінг з сервера: loopback HTTP-проксі (206 Partial Content) годує
  AVPlayer Range-запитами — файл не качається цілком
- Групування по папках з підзаголовками, сортування кліком по колонках
  (назва / артист / альбом / час / плейкаунти / лайки)
- Назви: ID3 (`AVAsset.commonMetadata`), фолбек — ім'я файлу без розширення;
  серверний формат `<Artist>,<Title>.mp3`, префікси `07 - ` і `(1991)` чистяться
- Тексти пісень: LRCLIB (синхронізовані, авто-скрол) + Genius фолбек, тогл 📜
- Статистика (власний FM-сервер замість Last.fm): скроблінг, now-playing, love/unlove,
  **плейкаунти** — локальний SQLite-дзеркало (`fmcache.db`) + офлайн-черга
  (`pending`, FIFO, повтор кожні ~5 хв), синхронізація зі `/api/stats` при старті,
  одноразовий імпорт локальної історії; клік по артисту/альбому, ⓘ у заголовку групи
  та пункти контекстного меню відкривають сторінки сервера у вікні-попапі
- Колонки через Home Assistant (Google Home Mini та ін.): кнопка виходу біля гучності, гучність
  синхронна в обидва боки, відтворення йде з музичного сервера (`shared/cast_server.py`, запускається
  по SSH), Mac лише керує і не засинає, поки колонка грає. Адреса й токен HA (як і токени FM та Genius)
  спільні з телефоном: `shared/settings.py` зливає їх на сервері, див. вкладку «Home Assistant»
- 🔀 рандомний порядок, ♡ лайк, 📜 тексти, медіа-клавіші + Now Playing
- Налаштування: бібліотека, статистика (URL сервера, токен, перевірка), тексти;
  конфіг імпортується одного разу з `~/dev/foobar-qt/config.json`
- Рескан / перепід'єднання SSH — контекстне меню таблиці

## Структура

| Файл | Призначення |
|---|---|
| `Sources/main.swift` | UI, таблиця з групуванням, транспорт, бекфілл |
| `Sources/Player.swift` | єдиний фасад відтворення: AVPlayer (цей Mac) або колонка |
| `Sources/HaClient.swift`, `HaSpeaker.swift`, `CastServer.swift` | Home Assistant WebSocket, одна колонка, URL-и з музичного сервера (без AppKit) |
| `Sources/SettingsSync.swift`, `OutputUI.swift` | спільні налаштування з телефоном; вибір виходу в плеєрі |
| `Sources/Library.swift` | скан локальний/SFTP, парсинг назв |
| `Sources/Sftp.swift` | `ssh` раннер + loopback HTTP-проксі |
| `Sources/Lyrics.swift` | LRCLIB/Genius, LRC-парсер |
| `shared/notes.py` | AI-нотатки: `notes.db` на музичному сервері (не в файлах музики), читається й пишеться по SSH |
| `Sources/FmServer.swift` | клієнт FM-сервера: черга, синк, сторінки |
| `Sources/FmCache.swift` | SQLite-кеш статистики + офлайн-черга |
| `Sources/FmInfoPanel.swift` | попап з WKWebView, клікабельні лейбли |
| `Sources/Settings.swift` | вікно налаштувань |
| `build.sh` | білд + іконка + стабільний підпис |

## Підпис і дозволи

Подпис `FooBar Dev Code Signing` (self-signed, login keychain) — TCC-дозволи
пам'ятаються між збірками. Ключ: SHA-1 `7B228DEF19A88C43B09524F85DA99C9AB55E16EC`.