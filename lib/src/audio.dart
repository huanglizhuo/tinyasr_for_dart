import 'dart:math';
import 'dart:typed_data';

import 'types.dart';

/// Sample rate of the audio every function of this package takes.
const int sampleRate = 16000;

/// Little-endian signed 16-bit mono samples, as recorders deliver them, as
/// floats in [-1, 1]. Throws [ArgumentError] on an odd number of bytes.
Float32List pcm16ToFloat(Uint8List bytes) {
  if (bytes.length.isOdd) {
    throw ArgumentError.value(bytes.length, 'bytes', 'odd number of bytes');
  }
  final data = ByteData.sublistView(bytes);
  final out = Float32List(bytes.length >> 1);
  for (var i = 0; i < out.length; i++) {
    out[i] = data.getInt16(i * 2, Endian.little) / 32768;
  }
  return out;
}

/// Decodes a WAV file (PCM 8/16/24/32 bit or 32-bit float, any channel count
/// and rate) to 16 kHz mono. Throws `TinyAsrException` on anything else.
/// Large files or resampling are CPU-heavy synchronous work: on a UI thread
/// call it from an isolate (such as `compute`).
Float32List decodeWav(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  String id(int at) => String.fromCharCodes(bytes, at, at + 4);
  if (bytes.length < 12 || id(0) != 'RIFF' || id(8) != 'WAVE') {
    throw const TinyAsrException('not a WAV file');
  }

  int? format;
  var channels = 0, rate = 0, align = 0, bits = 0;
  int? start;
  var end = 0;
  for (var at = 12; at + 8 <= bytes.length;) {
    final chunk = id(at);
    var size = data.getUint32(at + 4, Endian.little);
    final body = at + 8;
    final left = bytes.length - body;
    // Writers that could not seek back leave the length 0 or all ones.
    final open = chunk == 'data' && (size == 0 || size == 0xffffffff);
    // A cut-off file keeps the samples it has.
    if (open || size > left) size = left;
    if (chunk == 'fmt ' && size >= 16) {
      format = data.getUint16(body, Endian.little);
      channels = data.getUint16(body + 2, Endian.little);
      rate = data.getUint32(body + 4, Endian.little);
      align = data.getUint16(body + 12, Endian.little);
      bits = data.getUint16(body + 14, Endian.little);
      // WAVE_FORMAT_EXTENSIBLE: the real format starts the subformat GUID.
      if (format == 0xfffe && size >= 40) {
        format = data.getUint16(body + 24, Endian.little);
      }
    } else if (chunk == 'data') {
      start = body;
      end = body + size;
    }
    at = body + size + (size & 1);
  }

  if (format == null || start == null) {
    throw const TinyAsrException('WAV file without format or data');
  }
  final pcm = format == 1 && const [8, 16, 24, 32].contains(bits);
  if (!pcm && !(format == 3 && bits == 32)) {
    throw TinyAsrException('unsupported WAV format $format, $bits bit');
  }
  final width = bits ~/ 8;
  // The rate bounds keep a bad header from multiplying the output size.
  if (channels < 1 ||
      channels > 64 ||
      rate < 1000 ||
      rate > 768000 ||
      align != channels * width) {
    throw const TinyAsrException('bad WAV header');
  }

  double sample(int at) {
    if (format == 3) {
      final v = data.getFloat32(at, Endian.little);
      return v.isFinite ? v : 0;
    }
    return switch (width) {
      1 => (bytes[at] - 128) / 128,
      2 => data.getInt16(at, Endian.little) / 32768,
      3 =>
        (bytes[at] | bytes[at + 1] << 8 | data.getInt8(at + 2) << 16) / 8388608,
      _ => data.getInt32(at, Endian.little) / 2147483648,
    };
  }

  final mono = Float32List((end - start) ~/ align);
  for (var i = 0; i < mono.length; i++) {
    var sum = 0.0;
    for (var c = 0; c < channels; c++) {
      sum += sample(start + i * align + c * width);
    }
    mono[i] = sum / channels;
  }
  return rate == sampleRate ? mono : _resample(mono, rate);
}

/// Zero crossings of the sinc on each side, and table points between two.
const _lobes = 24, _steps = 512;

/// Band-limited resampling to [sampleRate] with a Blackman-windowed sinc.
final Float64List _sincTable = _buildTable();

Float64List _buildTable() {
  final table = Float64List(_lobes * _steps + 2);
  table[0] = 1;
  for (var i = 1; i < _lobes * _steps; i++) {
    final x = pi * i / _steps;
    final w = x / _lobes;
    table[i] = sin(x) / x * (0.42 + 0.5 * cos(w) + 0.08 * cos(2 * w));
  }
  return table;
}

Float32List _resample(Float32List input, int rate) {
  // Cutoff relative to the input's Nyquist, a little under the lower of the
  // two so that the filter has rolled off where aliasing would begin.
  final cutoff = 0.89 * min(1.0, sampleRate / rate);
  final table = _sincTable;
  final half = _lobes / cutoff;
  final out = Float32List(input.length * sampleRate ~/ rate);
  for (var i = 0; i < out.length; i++) {
    out[i] = _filter(input, table, i * rate / sampleRate, half, cutoff);
  }
  return out;
}

/// One output sample, at [center] in input samples. A function of its own
/// because the JIT runs this loop many times slower when it is inlined above.
double _filter(
  Float32List input,
  Float64List table,
  double center,
  double half,
  double cutoff,
) {
  final last = min(input.length - 1, (center + half).floor());
  var sum = 0.0;
  for (var j = max(0, (center - half).ceil()); j <= last; j++) {
    final at = (j - center).abs() * cutoff * _steps;
    final k = at.toInt();
    sum += input[j] * (table[k] + (table[k + 1] - table[k]) * (at - k));
  }
  return sum * cutoff;
}
