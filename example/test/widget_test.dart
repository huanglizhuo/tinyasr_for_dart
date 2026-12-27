import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tinyasr_example/audio_chunks.dart';

void main() {
  test('samples split between chunks are put back together', () {
    final whole = WholeSamples();
    final out = [
      for (final chunk in [
        [1],
        [2, 3],
        <int>[],
        [4, 5, 6],
        [7],
      ])
        ...whole.add(Uint8List.fromList(chunk)),
    ];
    expect(out, [1, 2, 3, 4, 5, 6]);
  });
}
