import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:tinyasr_for_dart/src/audio.dart';
import 'package:tinyasr_for_dart/src/types.dart';

List<int> u16(int v) => [v & 0xff, v >> 8 & 0xff];
List<int> u32(int v) => [...u16(v), ...u16(v >> 16)];

List<int> chunk(String id, List<int> body, [int? size]) => [
  ...id.codeUnits,
  ...u32(size ?? body.length),
  ...body,
  if (body.length.isOdd) 0,
];

List<int> fmt(int format, int channels, int rate, int bits) => chunk('fmt ', [
  ...u16(format),
  ...u16(channels),
  ...u32(rate),
  ...u32(rate * channels * bits ~/ 8),
  ...u16(channels * bits ~/ 8),
  ...u16(bits),
]);

Uint8List riff(List<List<int>> chunks) {
  final body = [...'WAVE'.codeUnits, for (final c in chunks) ...c];
  return Uint8List.fromList([
    ...'RIFF'.codeUnits,
    ...u32(body.length),
    ...body,
  ]);
}

/// [value] in [-1, 1) as one sample of the given format.
List<int> encode(double value, int format, int bits) {
  if (format == 3) {
    return (ByteData(
      4,
    )..setFloat32(0, value, Endian.little)).buffer.asUint8List();
  }
  final v = (value * (1 << (bits - 1))).round();
  if (bits == 8) return [v + 128];
  return [for (var i = 0; i < bits; i += 8) v >> i & 0xff];
}

/// Amplitude of the [hz] component of 16 kHz audio, ignoring the edges.
double amplitude(Float32List x, double hz) {
  var re = 0.0, im = 0.0;
  const skip = 800;
  for (var i = skip; i < x.length - skip; i++) {
    re += x[i] * cos(2 * pi * hz * i / 16000);
    im += x[i] * sin(2 * pi * hz * i / 16000);
  }
  return 2 * sqrt(re * re + im * im) / (x.length - 2 * skip);
}

Uint8List tone(double hz, int rate) => riff([
  fmt(1, 1, rate, 16),
  chunk('data', [
    for (var i = 0; i < rate; i++)
      ...encode(0.5 * sin(2 * pi * hz * i / rate), 1, 16),
  ]),
]);

void main() {
  test('pcm16ToFloat, also on an unaligned view', () {
    final bytes = Uint8List.fromList([9, 0, 0x80, 0xff, 0x7f, 0, 0x40]);
    expect(pcm16ToFloat(Uint8List.sublistView(bytes, 1)), [
      -1,
      32767 / 32768,
      0.5,
    ]);
    expect(() => pcm16ToFloat(Uint8List(3)), throwsArgumentError);
  });

  const values = [0.5, -0.5, -1.0, 0.0, 0.25];
  for (final (format, bits) in [(1, 8), (1, 16), (1, 24), (1, 32), (3, 32)]) {
    test('format $format, $bits bit', () {
      final wav = riff([
        chunk('JUNK', [1, 2, 3]), // odd length, padded
        fmt(format, 1, 16000, bits),
        chunk('data', [for (final v in values) ...encode(v, format, bits)]),
      ]);
      expect(decodeWav(wav), values);
    });
  }

  test('stereo is averaged; partial frame dropped', () {
    final wav = riff([
      fmt(1, 2, 16000, 16),
      chunk('data', [...encode(0.5, 1, 16), ...encode(-0.25, 1, 16), 1, 2]),
    ]);
    expect(decodeWav(wav), [0.125]);
  });

  test('WAVE_FORMAT_EXTENSIBLE', () {
    final wav = riff([
      chunk('fmt ', [
        ...fmt(0xfffe, 1, 16000, 32).sublist(8),
        ...u16(22),
        ...u16(32),
        ...u32(4),
        ...u16(3), // IEEE float
        ...List.filled(14, 0),
      ]),
      chunk('data', encode(0.75, 3, 32)),
    ]);
    expect(decodeWav(wav), [0.75]);
  });

  test('data length 0, all ones or past the end takes the rest', () {
    for (final size in [0, 0xffffffff, 1000]) {
      final wav = riff([
        fmt(1, 1, 16000, 16),
        chunk('data', [...encode(0.5, 1, 16), ...encode(0.25, 1, 16)], size),
      ]);
      expect(decodeWav(wav), [0.5, 0.25], reason: '$size');
    }
  });

  test('48 kHz to 16 kHz keeps 1 kHz and removes 10 kHz', () {
    final low = decodeWav(tone(1000, 48000));
    expect(low.length, 16000);
    expect(amplitude(low, 1000), closeTo(0.5, 0.005));
    // 10 kHz would alias to 6 kHz.
    final high = decodeWav(tone(10000, 48000));
    expect(
      high.map((v) => v.abs()).skip(800).take(14000).reduce(max),
      lessThan(0.002),
    );
  });

  test('other rates', () {
    for (final rate in [8000, 44100, 44101]) {
      final out = decodeWav(tone(1000, rate));
      expect(out.length, 16000);
      expect(amplitude(out, 1000), closeTo(0.5, 0.005), reason: '$rate');
    }
  });

  test('bad files throw TinyAsrException', () {
    final data = chunk('data', [0, 0]);
    for (final bad in [
      Uint8List(0),
      Uint8List.fromList('RIFF\x00\x00\x00\x00AVI '.codeUnits),
      riff([]),
      riff([data]),
      riff([fmt(1, 1, 16000, 16)]),
      riff([
        chunk('fmt ', [1, 0]),
        data,
      ]),
      riff([fmt(2, 1, 16000, 16), data]), // ADPCM
      riff([fmt(1, 1, 16000, 20), data]),
      riff([fmt(3, 1, 16000, 16), data]),
      riff([fmt(1, 0, 16000, 16), data]),
      riff([fmt(1, 1, 1, 16), data]),
      riff([fmt(1, 1, 0xffffffff, 16), data]),
      riff([
        chunk('LIST', [1, 2], 0xfffffff0),
      ]),
    ]) {
      expect(() => decodeWav(bad), throwsA(isA<TinyAsrException>()));
    }
  });
}
