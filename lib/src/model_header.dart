import 'dart:convert';
import 'dart:typed_data';

import 'model_catalog.dart';
import 'types.dart';

/// Reads the kind and languages from the start of an unpacked model file.
/// Throws [TinyAsrException] when [head] is not a valid model header.
(ModelKind, List<String>) parseModelHeader(Uint8List head) {
  final text = String.fromCharCodes(head.take(12));
  if (_tzfMagic.hasMatch(text)) {
    if (text[3] == '1' || text[3] == '2') {
      throw const TinyAsrException(
        'TZF1 and TZF2 speech models do not name their languages; '
        'use a newer model file',
      );
    }
    return (ModelKind.speech, _languages(ByteData.sublistView(head), 4));
  }
  if (text.startsWith('TPAR4\x00\x00\x00')) {
    return (ModelKind.paragraphs, const []);
  }
  if (text.startsWith('TLID')) return (ModelKind.languageId, const []);
  // ONNX: field 1 (ir_version), then field 2 (producer_name) = "silero".
  if (head.length >= 12 &&
      head[0] == 0x08 &&
      text.substring(2, 10) == '\x12\x06silero') {
    return (ModelKind.vad, const []);
  }
  throw const TinyAsrException('not a model file');
}

final _tzfMagic = RegExp('^TZF[1-7]');
final _langKey = RegExp(r'^lang\.(\d{1,3})$');

/// u32 count of (str, i32), then u32 count of (str, str), where str is u16
/// length + UTF-8, all little-endian. Bounded reads reject hostile counts.
List<String> _languages(ByteData data, int offset) {
  const bad = TinyAsrException('damaged speech model header');
  var at = offset;

  int u16() {
    if (at + 2 > data.lengthInBytes) throw bad;
    final v = data.getUint16(at, Endian.little);
    at += 2;
    return v;
  }

  int u32() {
    if (at + 4 > data.lengthInBytes) throw bad;
    final v = data.getUint32(at, Endian.little);
    at += 4;
    return v;
  }

  String str() {
    final n = u16();
    if (at + n > data.lengthInBytes) throw bad;
    final s = utf8.decode(
      Uint8List.view(data.buffer, data.offsetInBytes + at, n),
      allowMalformed: true,
    );
    at += n;
    return s;
  }

  int? count;
  final settings = u32();
  if (settings > 4096) throw bad;
  for (var i = 0; i < settings; i++) {
    final key = str();
    final value = u32(); // i32; a negative one fails the range check
    if (key == 'n_langs') count = value;
  }
  if (count == null || count < 1 || count > 256) throw bad;
  final names = List<String?>.filled(count, null);
  final strings = u32();
  if (strings > 4096) throw bad;
  for (var i = 0; i < strings; i++) {
    final key = str();
    final value = str();
    final match = _langKey.firstMatch(key);
    if (match == null) continue;
    final k = int.parse(match[1]!);
    if (k >= count) continue;
    if (value.isEmpty || value.length > 64) throw bad;
    names[k] = value;
  }
  return [for (final name in names) name ?? (throw bad)];
}
