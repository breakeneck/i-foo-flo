import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

// Builds tagged files byte by byte and runs the real shared/notes.py on them,
// like the server does (`python3 - <path>` with the script on stdin).

List<int> be32(int n) => [n >> 24 & 255, n >> 16 & 255, n >> 8 & 255, n & 255];
List<int> ss32(int n) => [n >> 21 & 127, n >> 14 & 127, n >> 7 & 127, n & 127];
List<int> le32(int n) => be32(n).reversed.toList();

List<int> utf16(String s, {bool bom = true, bool le = true}) {
  final out = <int>[if (bom) ...(le ? [0xFF, 0xFE] : [0xFE, 0xFF])];
  for (final u in s.codeUnits) {
    out.addAll(le ? [u & 255, u >> 8] : [u >> 8, u & 255]);
  }
  return out;
}

List<int> frame(String id, List<int> body,
    {required int ver, int flags = 0}) {
  return [
    ...ascii.encode(id),
    ...(ver == 4 ? ss32(body.length) : be32(body.length)),
    0,
    flags,
    ...body,
  ];
}

List<int> id3(int ver, List<int> frames,
        {int flags = 0, List<int> ext = const []}) =>
    [
      ...ascii.encode('ID3'),
      ver,
      0,
      flags,
      ...ss32(ext.length + frames.length + 20), // 20 bytes of padding
      ...ext,
      ...frames,
      ...List.filled(20, 0),
    ];

const fakeAudio = [0xFF, 0xFB, 0x90, 0x00, 1, 2, 3, 4];

List<int> unsync(List<int> b) {
  final o = <int>[];
  for (var i = 0; i < b.length; i++) {
    o.add(b[i]);
    if (b[i] == 0xFF && (i + 1 == b.length || b[i + 1] == 0 || b[i + 1] >= 0xE0)) {
      o.add(0);
    }
  }
  return o;
}

List<int> flac(List<String> comments, {bool padding = true}) {
  final vendor = utf8.encode('test');
  final vc = [
    ...le32(vendor.length),
    ...vendor,
    ...le32(comments.length),
    for (final c in comments) ...[...le32(utf8.encode(c).length), ...utf8.encode(c)],
  ];
  List<int> block(int type, List<int> d, bool last) =>
      [type | (last ? 0x80 : 0), ...be32(d.length).sublist(1), ...d];
  return [
    ...ascii.encode('fLaC'),
    ...block(0, List.filled(34, 7), false),
    if (padding) ...block(1, List.filled(100, 0), false),
    ...block(4, vc, false),
    ...block(1, List.filled(10, 0), true),
    ...fakeAudio,
  ];
}

Future<(int, String)> runRaw(String path) async {
  final p = await Process.start('python3', ['-', path]);
  p.stdin.write(File('../shared/notes.py').readAsStringSync());
  await p.stdin.close();
  final out = utf8.decodeStream(p.stdout);
  final err = await utf8.decodeStream(p.stderr);
  await out;
  return (await p.exitCode, err);
}

/// Runs on [bytes] and expects a failure (exit 1, a message, no JSON).
Future<void> runFails(List<int> bytes, String ext) async {
  final dir = Directory.systemTemp.createTempSync('notes_test');
  try {
    final f = File('${dir.path}/song.$ext')..writeAsBytesSync(Uint8List.fromList(bytes));
    final r = await runRaw(f.path);
    expect(r.$1, 1, reason: r.$2);
    expect(r.$2, isNotEmpty);
  } finally {
    dir.deleteSync(recursive: true);
  }
}

Future<Map<String, dynamic>> run(List<int> bytes, String ext) async {
  final dir = Directory.systemTemp.createTempSync('notes_test');
  try {
    final f = File('${dir.path}/song.$ext')..writeAsBytesSync(Uint8List.fromList(bytes));
    final p = await Process.start('python3', ['-', f.path]);
    p.stdin.write(File('../shared/notes.py').readAsStringSync());
    await p.stdin.close();
    final out = await utf8.decodeStream(p.stdout);
    final err = await utf8.decodeStream(p.stderr);
    expect(await p.exitCode, 0, reason: err);
    expect(err, isEmpty);
    return jsonDecode(out) as Map<String, dynamic>;
  } finally {
    dir.deleteSync(recursive: true);
  }
}

List<int> txxx16x(String k, String v) =>
    frame('TXXX', [1, ...utf16(k), 0, 0, ...utf16(v), 0, 0], ver: 3);

void main() {
  test('bundled notes.py is identical to shared/notes.py', () {
    expect(File('assets/notes.py').readAsStringSync(),
        File('../shared/notes.py').readAsStringSync(),
        reason: 'run: cp shared/notes.py mobile/assets/notes.py');
  });

  List<int> txxx16(String k, String v, int ver) => frame(
      'TXXX', [1, ...utf16(k), 0, 0, ...utf16(v), 0, 0],
      ver: ver);

  test('mp3 ID3v2.3, UTF-16 with BOM (what the desktop writes)', () async {
    final tag = id3(3, [
      ...frame('TIT2', [3, ...utf8.encode('Title')], ver: 3),
      ...txxx16('TRANSLATION', '[00:01.00]привіт\n---\nнотатка', 3),
      ...txxx16('word_translations', 'hi | привіт', 3), // desc is case-insensitive
      ...txxx16('OTHER', 'ignored', 3),
    ]);
    final r = await run([...tag, ...fakeAudio], 'mp3');
    expect(r, {
      'TRANSLATION': '[00:01.00]привіт\n---\nнотатка',
      'WORD_TRANSLATIONS': 'hi | привіт',
    });
  });

  test('mp3 ID3v2.3 with whole-tag unsynchronisation', () async {
    final frames = [
      ...txxx16('INTERPRETATION', 'про кохання 🎵', 3),
      ...txxx16('AI_CHAT', '▸ q\na', 3),
    ];
    final un = unsync(frames);
    expect(un.length, greaterThan(frames.length)); // BOMs were really escaped
    final tag = [
      ...ascii.encode('ID3'), 3, 0, 0x80, ...ss32(un.length),
      ...un,
    ];
    final r = await run([...tag, ...fakeAudio], 'mp3');
    expect(r, {'INTERPRETATION': 'про кохання 🎵', 'AI_CHAT': '▸ q\na'});
  });

  test('mp3 ID3v2.4, UTF-8, synchsafe sizes, extended header, 2 values',
      () async {
    List<int> t8(String k, String v) =>
        frame('TXXX', [3, ...utf8.encode(k), 0, ...utf8.encode(v)], ver: 4);
    final longText = 'я' * 200; // size needs more than 7 bits per byte
    final tag = id3(
      4,
      [
        ...frame('TPE1', [3, ...utf8.encode('A')], ver: 4),
        ...t8('TRANSLATION', longText),
        // two values separated by NUL: the first one counts
        ...frame('TXXX', [3, ...utf8.encode('INTERPRETATION'), 0, ...utf8.encode('one'), 0, ...utf8.encode('two')], ver: 4),
        // UTF-16BE without BOM
        ...frame('TXXX', [2, ...utf16('AI_CHAT', bom: false, le: false), 0, 0, ...utf16('чат', bom: false, le: false)], ver: 4),
      ],
      flags: 0x40,
      ext: [...ss32(6), 1, 0], // v2.4: size includes its own 4 bytes
    );
    final r = await run([...tag, ...fakeAudio], 'mp3');
    expect(r, {
      'TRANSLATION': longText,
      'INTERPRETATION': 'one',
      'AI_CHAT': 'чат',
    });
  });

  test('mp3 ID3v2.4 frame with unsynchronisation flag and length indicator',
      () async {
    final body = [3, ...utf8.encode('AI_CHAT'), 0, 0xFF, 0xFE, ...utf8.encode('x')];
    final un = unsync(body);
    final f = frame('TXXX', [...ss32(body.length), ...un], ver: 4, flags: 0x03);
    final r = await run([...id3(4, f), ...fakeAudio], 'mp3');
    expect(utf8.encode(r['AI_CHAT'] as String), [0xEF, 0xBF, 0xBD, 0xEF, 0xBF, 0xBD, 0x78],
        reason: 'invalid UTF-8 bytes become U+FFFD; the point is the frame is found');
  });

  test('mp3 without a tag, and an empty file', () async {
    expect(await run([...fakeAudio, ...fakeAudio], 'mp3'), isEmpty);
    expect(await run([], 'mp3'), isEmpty);
  });

  test('mp3 with a tag but no notes', () async {
    final tag = id3(3, frame('TIT2', [3, ...utf8.encode('x')], ver: 3));
    expect(await run([...tag, ...fakeAudio], 'mp3'), isEmpty);
  });

  test('FLAC Vorbis comments, key case-insensitive, first value wins',
      () async {
    final r = await run(
        flac(['ARTIST=A', 'translation=один', 'AI_CHAT=чат', 'AI_CHAT=second']),
        'flac');
    expect(r, {'TRANSLATION': 'один', 'AI_CHAT': 'чат'});
  });

  test('FLAC without comments of ours', () async {
    expect(await run(flac(['TITLE=x']), 'flac'), isEmpty);
  });

  test('missing file: exit 1 with a message, not {}', () async {
    final r = await runRaw('/nonexistent/dir/song.mp3');
    expect(r.$1, 1);
    expect(r.$2, contains('notes.py'));
  });

  test('truncated or corrupt tags: exit 1', () async {
    final tag = id3(3, [
      ...txxx16('TRANSLATION', 'a long enough text to cut', 3),
    ]);
    final all = [...tag, ...fakeAudio];
    await runFails(all.sublist(0, 30), 'mp3'); // tag cut short
    await runFails(all.sublist(0, 7), 'mp3'); // header cut short
    final fl = flac(['TRANSLATION=abc']);
    await runFails(fl.sublist(0, 80), 'flac');
    await runFails(fl.sublist(0, 6), 'flac');
    // frame size claims more than the tag holds
    final bad = id3(3, [...ascii.encode('TXXX'), ...be32(5000), 0, 0, 1, 2, 3]);
    await runFails(bad, 'mp3');
  });

  group('notes database', () {
    late Directory dir;
    late String db;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('notes_db');
      db = '${dir.path}/sub/notes.db';
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Future<(int, String, String)> go(List<String> args, {String? payload}) async {
      final p = await Process.start('python3', ['-', ...args],
          environment: {'FOOFLO_NOTES_DB': db});
      final script = File('../shared/notes.py').readAsStringSync();
      p.stdin.write(payload == null
          ? script
          : 'FBS_PAYLOAD = "${base64.encode(utf8.encode(jsonEncode(payload.isEmpty ? [] : jsonDecode(payload))))}"\n$script');
      await p.stdin.close();
      final o = utf8.decodeStream(p.stdout);
      final e = await utf8.decodeStream(p.stderr);
      return (await p.exitCode, await o, e);
    }

    Map<String, dynamic> item(String kind, String artist, String title, String text,
            [num at = 1]) =>
        {'kind': kind, 'artist': artist, 'title': title, 'path': '/m/x.mp3', 'text': text, 'created_at': at};

    Future<void> put(List<Map<String, dynamic>> items) async {
      final r = await go(['--put'], payload: jsonEncode(items));
      expect(r.$1, 0, reason: r.$3);
      expect(jsonDecode(r.$2), {'ok': items.length});
    }

    Future<Map<String, dynamic>> get(String file, String a, String t) async {
      final r = await go([file, a, t]);
      expect(r.$1, 0, reason: r.$3);
      return jsonDecode(r.$2) as Map<String, dynamic>;
    }

    String mk(String name, List<int> bytes) {
      final f = File('${dir.path}/$name')..writeAsBytesSync(bytes);
      return f.path;
    }

    test('put creates the database, read returns it (also for m4a)', () async {
      await put([item('TRANSLATION', 'A', 'T', 'переклад')]);
      expect(Directory('${dir.path}/sub').existsSync(), isTrue);
      final m4a = mk('s.m4a', [0, 0, 0, 8, 1, 2, 3, 4]);
      expect(await get(m4a, 'A', 'T'), {'TRANSLATION': 'переклад'});
      expect(await get(m4a, 'A', 'Other'), isEmpty);
    });

    test('a row overrides the tag; empty text deletes the tag note', () async {
      final f = mk('s.flac', flac(['TRANSLATION=old', 'AI_CHAT=chat', 'INTERPRETATION=int']));
      await put([item('TRANSLATION', 'A', 'T', 'new'), item('AI_CHAT', 'A', 'T', '')]);
      expect(await get(f, 'A', 'T'),
          {'TRANSLATION': 'new', 'INTERPRETATION': 'int'});
      // without artist/title only the tag is read
      expect((await go([f])).$2.contains('chat'), isTrue);
    });

    test('key is case-insensitive with Cyrillic, NFC and trimmed', () async {
      await put([item('AI_CHAT', 'Кіно', 'Зірка', 'x')]);
      final m4a = mk('s.m4a', [1]);
      expect(await get(m4a, '  кІНО ', 'зірка'), {'AI_CHAT': 'x'});
      expect(await get(m4a, 'Кіно', 'Зірка'), {'AI_CHAT': 'x'});
      // decomposed й
      expect(await get(m4a, 'Кіно', 'Зірка'.replaceAll('і', 'і')), {'AI_CHAT': 'x'});
      await put([item('AI_CHAT', 'Йога', 'й', 'nfc', 2)]);
      expect(await get(m4a, 'Йога'.replaceAll('Й', 'И\u0306'), 'и\u0306'), {'AI_CHAT': 'nfc'});
    });

    test('an older created_at does not replace a newer row', () async {
      await put([item('TRANSLATION', 'A', 'T', 'newer', 10)]);
      await put([item('TRANSLATION', 'A', 'T', 'older', 5)]);
      final m4a = mk('s.m4a', [1]);
      expect(await get(m4a, 'A', 'T'), {'TRANSLATION': 'newer'});
      await put([item('TRANSLATION', 'A', 'T', 'latest', 11)]);
      expect(await get(m4a, 'A', 'T'), {'TRANSLATION': 'latest'});
    });

    test('large payload (> 200 KB) and awkward text', () async {
      final big = List.filled(30000, 'рядок з «лапками» і "quotes"').join('\n');
      const nasty = "it's \"q\" \\ \$HOME `x` \nFBS_PY\nEOF\n'; drop table notes; --";
      expect(big.length > 200 * 1024, isTrue);
      await put([item('TRANSLATION', 'A', 'T', big), item('AI_CHAT', 'A', 'T', nasty)]);
      final m4a = mk('s.m4a', [1]);
      final r = await get(m4a, 'A', 'T');
      expect(r['TRANSLATION'], big);
      expect(r['AI_CHAT'], nasty);
    });

    test('corrupt tag with database rows: rows, exit 0, message on stderr', () async {
      final good = id3(3, txxx16x('TRANSLATION', 'a long enough text to cut'));
      final bad = mk('c.mp3', [...good, ...fakeAudio].sublist(0, 30));
      await put([item('TRANSLATION', 'A', 'T', 'db')]);
      final r = await go([bad, 'A', 'T']);
      expect(r.$1, 0);
      expect(jsonDecode(r.$2), {'TRANSLATION': 'db'});
      expect(r.$3, isNotEmpty);
      final none = await go([bad, 'A', 'Nothing']);
      expect(none.$1, 1);
      final missing = await go(['/nonexistent/x.mp3', 'A', 'T']);
      expect(missing.$1, 0);
      expect(jsonDecode(missing.$2), {'TRANSLATION': 'db'});
    });

    test('a read never creates the database; an unreadable one is an error', () async {
      final m4a = mk('s.m4a', [1]);
      expect(await get(m4a, 'A', 'T'), isEmpty);
      expect(File(db).existsSync(), isFalse);
      expect(Directory('${dir.path}/sub').existsSync(), isFalse);
      Directory('${dir.path}/sub').createSync();
      File(db).writeAsStringSync('this is not an sqlite database' * 50);
      final r = await go([m4a, 'A', 'T']);
      expect(r.$1, 1);
      expect(r.$3, contains('notes.py'));
    });

    test('the audio file is never modified', () async {
      final bytes = [...id3(3, txxx16x('TRANSLATION', 'tagged')), ...fakeAudio];
      final f = mk('s.mp3', bytes);
      final before = File(f).statSync().modified;
      await put([item('TRANSLATION', 'A', 'T', 'db')]);
      await get(f, 'A', 'T');
      expect(File(f).readAsBytesSync(), bytes);
      expect(File(f).statSync().modified, before);
    });

    test('bad payload writes nothing', () async {
      final r = await go(['--put'], payload: jsonEncode([item('TRANSLATION', 'A', 'T', 'x'), item('BOGUS', 'A', 'T', 'y')]));
      expect(r.$1, 1);
      final m4a = mk('s.m4a', [1]);
      expect(await get(m4a, 'A', 'T'), isEmpty);
    });
  });
}
