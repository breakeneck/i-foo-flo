import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:foofloo/src/core/text.dart';

void main() {
  test('cleanQueryTitle matches the shared vectors', () {
    final v = jsonDecode(File('../shared/query_title_vectors.json').readAsStringSync()) as List;
    expect(v, isNotEmpty);
    for (final e in v) {
      expect(cleanQueryTitle(e['input'] as String), e['output'], reason: 'input: ${e['input']}');
    }
  });

  test('formatDuration', () {
    expect(formatDuration(const Duration(seconds: 65)), '1:05');
    expect(formatDuration(Duration.zero), '0:00');
    expect(formatDuration(const Duration(minutes: 75, seconds: 3)), '75:03');
    expect(formatDuration(const Duration(seconds: -4)), '0:00');
  });

  test('naturalCompare', () {
    expect(naturalCompare('2 a', '10 a'), lessThan(0));
    expect(naturalCompare('Track 10', 'track 2'), greaterThan(0));
    expect(naturalCompare('ABC', 'abc'), 0);
    expect(naturalCompare('01', '1'), 0);
    expect(naturalCompare('a', 'ab'), lessThan(0));
    expect(naturalCompare('Пісня 2', 'пісня 10'), lessThan(0));
    final l = ['10', '9', '1', '02']..sort(naturalCompare);
    expect(l, ['1', '02', '9', '10']);
  });
}
