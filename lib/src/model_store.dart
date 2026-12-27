import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'model_catalog.dart';
import 'types.dart';

/// A model file in a [ModelStore], ready to load.
class InstalledModel {
  const InstalledModel(this.path, this.kind, this.languages);

  final String path;
  final ModelKind kind;

  /// Read from the file itself. Empty unless [kind] is [ModelKind.speech].
  final List<String> languages;
}

/// Model files in one directory, downloaded or imported.
class ModelStore {
  /// [directory] is created when needed. [baseUrl] serves the "$name.gz"
  /// files, for a mirror; downloads are checked against the official sha256
  /// whatever it is.
  ModelStore(this.directory, {Uri? baseUrl})
    : baseUrl = baseUrl ?? ModelCatalog.baseUrl;

  final Directory directory;
  final Uri baseUrl;

  final _jobs = <String, _Job>{};

  /// Downloads, checks and unpacks [model]. Returns at once when it is
  /// installed. An interrupted or cancelled download resumes at the next call.
  /// [onProgress] gets compressed bytes: received so far and in total.
  Future<InstalledModel> download(
    ModelFile model, {
    void Function(int received, int total)? onProgress,
    CancelToken? cancel,
  }) async {
    cancel?.throwIfCancelled();
    final name = model.name;
    if (!_isFileName(name)) throw TinyAsrException('bad model name: $name');
    var job = _jobs[name];
    // A cancelled download may still be closing its .part file.
    while (job != null && job.aborted) {
      await job.done.then((_) {}, onError: (_) {});
      job = _jobs[name];
    }
    final present = installed(name);
    if (present != null) return present;

    final waiter = _Waiter(onProgress, cancel);
    if (job != null) {
      job.waiters.add(waiter);
    } else {
      final started = _jobs[name] = _Job()..waiters.add(waiter);
      started.done = _download(
        model,
        started,
      ).whenComplete(() => _jobs.remove(name));
      started.done.then(
        (result) {
          for (final w in started.waiters) {
            w.result.complete(result);
          }
        },
        onError: (Object error, StackTrace stack) {
          for (final w in started.waiters) {
            w.result.completeError(error, stack);
          }
        },
      );
    }
    return waiter.result.future;
  }

  Future<InstalledModel> _download(ModelFile model, _Job job) async {
    await directory.create(recursive: true);
    final target = _path(model.name);
    final part = File('$target.gz.part');
    final temp = _path('.tmp-${model.name}');

    // A complete .part is left when the app stopped before unpacking.
    if (!part.existsSync() || part.lengthSync() != model.downloadBytes) {
      await _fetch(model, part, job);
    }
    job.check();
    try {
      final found = await _verifyAndUnpack(part.path, temp, model.sha256);
      if (found == null) {
        await part.delete();
        throw TinyAsrException('checksum mismatch for ${model.name}.gz');
      }
      job.check();
      File(temp).renameSync(target);
      if (part.existsSync()) part.deleteSync();
      return InstalledModel(target, found.$1, found.$2);
    } finally {
      _remove(temp);
    }
  }

  /// Completes [part] from the server.
  Future<void> _fetch(ModelFile model, File part, _Job job) async {
    final base = baseUrl.path.endsWith('/')
        ? baseUrl
        : baseUrl.replace(path: '${baseUrl.path}/');
    final url = base.resolve('${Uri.encodeComponent(model.name)}.gz');
    // Zone value: lets the tests shorten the timeout without a public option.
    final stall =
        Zone.current[#tinyasrStallTimeout] as Duration? ??
        const Duration(seconds: 30);
    final total = model.downloadBytes;
    final client = HttpClient()
      ..connectionTimeout = stall
      ..findProxy = HttpClient.findProxyFromEnvironment
      // The sha256 is of the bytes as served, even if labelled gzip-encoded.
      ..autoUncompress = false;
    try {
      // The second attempt is for a .part the server cannot continue.
      for (var attempt = 0; attempt < 2; attempt++) {
        job.check();
        var received = part.existsSync() ? part.lengthSync() : 0;
        if (received > total) {
          part.deleteSync();
          received = 0;
        }
        final request = await client.getUrl(url).timeout(stall);
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        if (received > 0) {
          request.headers.set(HttpHeaders.rangeHeader, 'bytes=$received-');
        }
        final response = await request.close().timeout(stall);
        final status = response.statusCode;
        final range = response.headers.value(HttpHeaders.contentRangeHeader);
        if (status == HttpStatus.requestedRangeNotSatisfiable ||
            status == HttpStatus.partialContent &&
                !(range?.startsWith('bytes $received-') ?? false)) {
          await response.listen(null).cancel();
          if (part.existsSync()) part.deleteSync();
          continue;
        }
        if (status == HttpStatus.ok) {
          received = 0;
        } else if (status != HttpStatus.partialContent) {
          throw TinyAsrException('HTTP $status for $url');
        }
        final out = await part.open(
          mode: received == 0 ? FileMode.write : FileMode.append,
        );
        var tooLong = false;
        try {
          await for (final chunk in response.timeout(stall)) {
            received += chunk.length;
            if (tooLong = received > total) break;
            await out.writeFrom(chunk);
            job.report(received, total);
          }
        } finally {
          await out.close();
        }
        if (tooLong) {
          part.deleteSync();
          throw TinyAsrException('$url is larger than $total bytes');
        }
        if (received < total) {
          throw TinyAsrException('$url ended early, at $received of $total');
        }
        return;
      }
      throw TinyAsrException('cannot download $url: bad range responses');
    } finally {
      client.close(force: true);
    }
  }

  /// Copies a model file the user already has, `.gz` or not, into the store.
  /// The kind comes from the contents, not from the name. Throws
  /// [TinyAsrException] when it is not a model file.
  Future<InstalledModel> import(String path) async {
    await directory.create(recursive: true);
    final temp = _path(
      '.tmp-import-${DateTime.now().microsecondsSinceEpoch}-'
      '${Random().nextInt(1 << 32)}',
    );
    try {
      final (kind, languages) = await _unpackImport(path, temp);
      final target = _path(_importName(path, kind));
      File(temp).renameSync(target);
      return InstalledModel(target, kind, languages);
    } finally {
      _remove(temp);
    }
  }

  /// The installed file called [name] ("zh.tzf"), or null.
  InstalledModel? installed(String name) {
    if (!_isFileName(name) || _isTemporary(name)) return null;
    final path = _path(name);
    try {
      if (FileSystemEntity.typeSync(path) != FileSystemEntityType.file) {
        return null;
      }
      final (kind, languages) = _inspect(path);
      return InstalledModel(path, kind, languages);
    } on TinyAsrException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  /// Every model in the store, sorted by path.
  List<InstalledModel> list() {
    if (!directory.existsSync()) return [];
    return [
      for (final file in directory.listSync().whereType<File>())
        ?installed(_baseName(file.path)),
    ]..sort((a, b) => a.path.compareTo(b.path));
  }

  /// Deletes the file called [name] and any partial download of it.
  Future<void> delete(String name) async {
    if (!_isFileName(name)) throw TinyAsrException('bad model name: $name');
    final job = _jobs[name];
    if (job != null) {
      job.abort();
      await job.done.then((_) {}, onError: (_) {});
    }
    _remove(_path(name));
    _remove(_path('$name.gz.part'));
    _remove(_path('.tmp-$name'));
  }

  String _path(String name) => '${directory.path}/$name';
}

/// One download, shared by every caller asking for the same model.
class _Job {
  final waiters = <_Waiter>{};
  late final Future<InstalledModel> done;
  bool aborted = false;

  void report(int received, int total) {
    for (final w in waiters.toList()) {
      if (w.cancel?.isCancelled ?? false) continue;
      try {
        w.onProgress?.call(received, total);
      } catch (error, stack) {
        waiters.remove(w);
        w.result.completeError(error, stack);
      }
    }
    check();
  }

  /// Drops cancelled callers, and throws when nobody is left to download for.
  void check() {
    for (final w in waiters.toList()) {
      if (w.cancel?.isCancelled ?? false) {
        waiters.remove(w);
        w.result.completeError(const CancelledException());
      }
    }
    if (waiters.isEmpty) {
      aborted = true;
      throw const CancelledException();
    }
  }

  void abort() {
    aborted = true;
    for (final w in waiters) {
      w.result.completeError(const CancelledException());
    }
    waiters.clear();
  }
}

class _Waiter {
  _Waiter(this.onProgress, this.cancel);

  final void Function(int received, int total)? onProgress;
  final CancelToken? cancel;
  final result = Completer<InstalledModel>();
}

/// No model is close to this; it stops a hostile .gz from filling the disk.
const _maxUnpacked = 512 * 1024 * 1024;

bool _isFileName(String name) =>
    name.isNotEmpty &&
    name != '.' &&
    name != '..' &&
    !name.contains(RegExp(r'[/\\\x00]'));

bool _isTemporary(String name) =>
    name.startsWith('.') || name.endsWith('.part');

String _baseName(String path) =>
    path.substring(path.lastIndexOf(Platform.pathSeparator) + 1);

void _remove(String path) {
  final file = File(path);
  if (file.existsSync()) file.deleteSync();
}

String _importName(String source, ModelKind kind) {
  switch (kind) {
    case ModelKind.vad:
      return ModelCatalog.vad.name;
    case ModelKind.paragraphs:
      return ModelCatalog.paragraphs.name;
    case ModelKind.languageId:
      return ModelCatalog.languageId.name;
    case ModelKind.speech:
      var name = _baseName(source);
      if (name.endsWith('.gz')) name = name.substring(0, name.length - 3);
      // A leading dot would hide it from list().
      name = name.replaceFirst(RegExp(r'^\.+'), '').replaceAll(r'\', '_');
      if (name.isEmpty) return 'model.tzf';
      return name.endsWith('.tzf') ? name : '$name.tzf';
  }
}

// The two functions below are top-level so that the closures given to
// Isolate.run capture only what they can send.

/// Null when the sha256 differs.
Future<(ModelKind, List<String>)?> _verifyAndUnpack(
  String part,
  String temp,
  String expected,
) => Isolate.run(() {
  late Digest digest;
  final hash = sha256.startChunkedConversion(
    ChunkedConversionSink.withCallback((d) => digest = d.single),
  );
  _readChunks(part, hash.add);
  hash.close();
  if (digest.toString() != expected) return null;
  _gunzip(part, temp);
  return _inspect(temp);
});

Future<(ModelKind, List<String>)> _unpackImport(String source, String temp) =>
    Isolate.run(() {
      final input = File(source).openSync();
      final Uint8List magic;
      try {
        magic = input.readSync(2);
      } finally {
        input.closeSync();
      }
      if (magic.length == 2 && magic[0] == 0x1f && magic[1] == 0x8b) {
        _gunzip(source, temp, checkTrailer: true);
      } else {
        final out = File(temp).openSync(mode: FileMode.write);
        try {
          _readChunks(source, out.writeFromSync);
        } finally {
          out.closeSync();
        }
      }
      return _inspect(temp);
    });

void _readChunks(String path, void Function(Uint8List) onChunk) {
  final input = File(path).openSync();
  try {
    while (true) {
      final chunk = input.readSync(64 * 1024);
      if (chunk.isEmpty) break;
      onChunk(chunk);
    }
  } finally {
    input.closeSync();
  }
}

/// Dart's gzip decoder accepts a truncated stream silently, so [checkTrailer]
/// compares the output with the CRC32 and size at the end of the file.
/// A download does not need it: its sha256 already matched.
// ponytail: checkTrailer rejects multi-member (concatenated) gzip files.
void _gunzip(String source, String target, {bool checkTrailer = false}) {
  final out = File(target).openSync(mode: FileMode.write);
  try {
    final sink = _UnpackSink(out, checkTrailer);
    final decoder = gzip.decoder.startChunkedConversion(sink);
    _readChunks(source, decoder.add);
    decoder.close();
    if (!checkTrailer) return;
    final input = File(source).openSync();
    try {
      final size = input.lengthSync();
      if (size < 18) throw const TinyAsrException('truncated gzip file');
      input.setPositionSync(size - 8);
      final trailer = ByteData.sublistView(input.readSync(8));
      if (trailer.getUint32(0, Endian.little) != sink.crc ^ 0xffffffff ||
          trailer.getUint32(4, Endian.little) != sink.length & 0xffffffff) {
        throw const TinyAsrException('truncated or damaged gzip file');
      }
    } finally {
      input.closeSync();
    }
  } on FormatException catch (e) {
    throw TinyAsrException('damaged gzip file: ${e.message}');
  } finally {
    out.closeSync();
  }
}

final Uint32List _crcTable = Uint32List.fromList([
  for (var n = 0; n < 256; n++)
    Iterable<int>.generate(
      8,
    ).fold(n, (c, _) => c.isOdd ? 0xedb88320 ^ (c >> 1) : c >> 1),
]);

class _UnpackSink implements Sink<List<int>> {
  _UnpackSink(this.out, this.withCrc);

  final RandomAccessFile out;
  final bool withCrc;
  int length = 0;
  int crc = 0xffffffff;

  @override
  void add(List<int> data) {
    length += data.length;
    if (length > _maxUnpacked) {
      throw const TinyAsrException('unpacked file is too large for a model');
    }
    if (withCrc) {
      final table = _crcTable;
      var c = crc;
      for (var i = 0; i < data.length; i++) {
        c = table[(c ^ data[i]) & 0xff] ^ (c >> 8);
      }
      crc = c;
    }
    out.writeFromSync(data);
  }

  @override
  void close() {}
}

/// The kind of the model file at [path], and its languages if it has any.
/// Throws [TinyAsrException] when it is not a model file.
(ModelKind, List<String>) _inspect(String path) {
  final file = File(path).openSync();
  try {
    final head = file.readSync(12);
    final text = String.fromCharCodes(head);
    if (text.startsWith(RegExp('TZF[1-7]'))) {
      if (text[3] == '1' || text[3] == '2') {
        throw const TinyAsrException(
          'TZF1 and TZF2 speech models do not name their languages; '
          'use a newer model file',
        );
      }
      file.setPositionSync(4);
      return (ModelKind.speech, _languages(file));
    }
    if (text.startsWith('TPAR4\x00\x00\x00')) {
      return (ModelKind.paragraphs, const []);
    }
    if (text.startsWith('TLID')) return (ModelKind.languageId, const []);
    // ONNX: field 1 (ir_version), then field 2 (producer_name) = "silero".
    if (head.length == 12 &&
        head[0] == 0x08 &&
        text.substring(2, 10) == '\x12\x06silero') {
      return (ModelKind.vad, const []);
    }
    throw const TinyAsrException('not a model file');
  } finally {
    file.closeSync();
  }
}

/// Reads the settings of a TZF3+ header: u32 count of (str, i32), then u32
/// count of (str, str), where str is u16 length + UTF-8, all little-endian.
/// Lengths come from the file: a short read ends every loop.
List<String> _languages(RandomAccessFile file) {
  const bad = TinyAsrException('damaged speech model header');
  Uint8List bytes(int n) {
    final b = file.readSync(n);
    if (b.length != n) throw bad;
    return b;
  }

  int u16() => ByteData.sublistView(bytes(2)).getUint16(0, Endian.little);
  int u32() => ByteData.sublistView(bytes(4)).getUint32(0, Endian.little);
  String str() => utf8.decode(bytes(u16()), allowMalformed: true);

  int? count;
  for (var i = u32(); i > 0; i--) {
    final key = str();
    final value = u32(); // i32; a negative one fails the range check
    if (key == 'n_langs') count = value;
  }
  if (count == null || count < 1 || count > 256) throw bad;
  final names = List<String?>.filled(count, null);
  for (var i = u32(); i > 0; i--) {
    final key = str();
    final value = str();
    final match = RegExp(r'^lang\.(\d{1,3})$').firstMatch(key);
    if (match == null) continue;
    final k = int.parse(match[1]!);
    if (k >= count) continue;
    if (value.isEmpty || value.length > 64) throw bad;
    names[k] = value;
  }
  return [for (final name in names) name ?? (throw bad)];
}
