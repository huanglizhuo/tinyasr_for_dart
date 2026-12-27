import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'model_catalog.dart';
import 'model_header.dart';
import 'types.dart';
import 'web_interop.dart';

/// A model file in a Web [ModelStore], addressed by a virtual path string.
class InstalledModel {
  const InstalledModel(this.path, this.kind, this.languages);

  final String path;
  final ModelKind kind;
  final List<String> languages;
}

const _cacheName = 'tinyasr_for_dart_models';
const _cacheUrlPrefix = 'https://tinyasr.invalid/models/';

/// Unpacked model bytes shared with `TinyAsr.load` in this page (and its main
/// isolate). The worker receives its own copy, so page reloads re-fetch from
/// Cache Storage when available.
final Map<String, Uint8List> _webBytes = {};
final Map<String, InstalledModel> _webMeta = {};
final Map<String, Future<void>> _hydrations = {};

Future<CacheJS?> _openCache() async {
  try {
    final storage = globalContext['caches'] as JSObject?;
    if (storage == null) return null;
    final obj =
        (await (storage.callMethod<JSPromise>(
              'open'.toJS,
              _cacheName.toJS,
            )).toDart)
            as JSObject?;
    return obj == null ? null : CacheJS(obj);
  } catch (_) {
    return null;
  }
}

extension type CacheJS(JSObject _) implements JSObject {
  external JSPromise<JSAny?> match(JSString url);
  external JSPromise<JSAny?> put(JSString url, JSObject response);
  external JSPromise<JSAny?> delete(JSString url);
  external JSPromise<JSArray> keys();
}

String _virtualPath(String dir, String name) =>
    '${dir.endsWith('/') ? dir.substring(0, dir.length - 1) : dir}/$name';

String _cacheKey(String dir, String name) =>
    '$_cacheUrlPrefix${Uri.encodeComponent(dir)}/${Uri.encodeComponent(name)}';

Future<void> _persist(String dir, String name, Uint8List bytes) async {
  final cache = await _openCache();
  if (cache == null) return;
  try {
    await cache
        .put(
          _cacheKey(dir, name).toJS,
          ResponseJS.create(Uint8List.fromList(bytes).toJS),
        )
        .toDart;
  } catch (_) {
    // Quota or private browsing restrictions: the in-memory copy still works.
  }
}

Future<void> _hydrate(String dir) => _hydrations.putIfAbsent(dir, () async {
  final cache = await _openCache();
  if (cache == null) return;
  try {
    final keys = (await cache.keys().toDart).toDart;
    final prefix = '$_cacheUrlPrefix${Uri.encodeComponent(dir)}/';
    await Future.wait([
      for (final item in keys)
        if ((item as JSObject)['url'] case JSString url
            when url.toDart.startsWith(prefix))
          () async {
            try {
              final hit = await cache.match(url).toDart;
              if (hit == null) return;
              final response = hit as ResponseJS;
              final bytes = (await response.arrayBuffer().toDart).toDart
                  .asUint8List();
              final name = Uri.decodeComponent(
                url.toDart.substring(prefix.length),
              );
              final header = parseModelHeader(
                Uint8List.sublistView(bytes, 0, min(bytes.length, 65536)),
              );
              final path = _virtualPath(dir, name);
              _webBytes[path] = bytes;
              _webMeta[path] = InstalledModel(path, header.$1, header.$2);
            } catch (_) {
              // Ignore unreadable cache entries.
            }
          }(),
    ]);
  } catch (_) {
    // Cache Storage unavailable.
  }
});

/// Resolves a Web model source (virtual path from [ModelStore], HTTP/asset URL,
/// or `blob:` URL) to uncompressed model bytes.
Future<Uint8List> resolveWebModelBytes(String source) async {
  final cached = _webBytes[source];
  if (cached != null) return cached;
  if (source.startsWith('https://tinyasr.invalid/')) {
    final cache = await _openCache();
    if (cache != null) {
      final hit = await cache.match(source.toJS).toDart;
      if (hit != null) {
        return (await (hit as ResponseJS).arrayBuffer().toDart).toDart
            .asUint8List();
      }
    }
  }
  return fetchBytes(source);
}

/// Model store for the browser.
///
/// There is no filesystem on Web: [directory] is a namespace string (e.g.
/// `'models'`), downloaded/imported models are kept in memory and persisted in
/// the browser's Cache Storage when available, and the returned
/// [InstalledModel.path] can be passed directly to `TinyAsr.load`.
class ModelStore {
  /// [baseUrl] serves the `"$name.gz"` files and must allow CORS in browsers.
  ModelStore(this.directory, {Uri? baseUrl})
    : baseUrl = baseUrl ?? ModelCatalog.baseUrl,
      _root = _trimSlash(directory) {
    _ready = _hydrate(_root);
  }

  final String directory;
  final Uri baseUrl;
  final String _root;
  late final Future<void> _ready;
  final _jobs = <String, _WebJob>{};
  final Map<String, Uint8List> _partials = {};

  /// Completes once Cache Storage entries for this directory are loaded into
  /// the synchronous [installed]/[list] views. Await before reading `list()`
  /// right after page load if persisted models should be visible immediately.
  Future<void> get ready => _ready;

  Future<InstalledModel> download(
    ModelFile model, {
    void Function(int received, int total)? onProgress,
    CancelToken? cancel,
  }) async {
    cancel?.throwIfCancelled();
    final name = model.name;
    if (!_isFileName(name)) throw TinyAsrException('bad model name: $name');
    final path = _virtualPath(_root, name);
    await _ready;
    final present = _webMeta[path];
    if (present != null && _webBytes.containsKey(path)) return present;
    var job = _jobs[name];
    while (job != null && job.aborted) {
      await job.done.then((_) {}, onError: (_) {});
      job = _jobs[name];
    }
    if (_webMeta.containsKey(path) && _webBytes.containsKey(path)) {
      return _webMeta[path]!;
    }
    final waiter = _WebWaiter(onProgress, cancel);
    if (job != null) {
      job.waiters.add(waiter);
    } else {
      final started = _jobs[name] = _WebJob()..waiters.add(waiter);
      started.done = _download(
        model,
        started,
      ).whenComplete(() => _jobs.remove(name));
      started.done.then(
        (result) {
          for (final w in started.waiters) {
            if (!w.result.isCompleted) w.result.complete(result);
          }
        },
        onError: (Object error, StackTrace stack) {
          for (final w in started.waiters) {
            if (!w.result.isCompleted) w.result.completeError(error, stack);
          }
        },
      );
    }
    return waiter.result.future;
  }

  Future<InstalledModel> _download(ModelFile model, _WebJob job) async {
    final compressed = await _fetchCompressed(model, job);
    job.check();
    if (sha256.convert(compressed).toString() != model.sha256) {
      _partials.remove(model.name);
      throw TinyAsrException('checksum mismatch for ${model.name}.gz');
    }
    final unpacked = await gunzipBytes(compressed, maxBytes: _maxUnpacked);
    job.check();
    final (kind, languages) = parseModelHeader(
      Uint8List.sublistView(unpacked, 0, min(unpacked.length, 65536)),
    );
    _partials.remove(model.name);
    return _store(model.name, unpacked, kind, languages);
  }

  Future<Uint8List> _fetchCompressed(ModelFile model, _WebJob job) async {
    final base = baseUrl.path.endsWith('/')
        ? baseUrl
        : baseUrl.replace(path: '${baseUrl.path}/');
    final url = base
        .resolve('${Uri.encodeComponent(model.name)}.gz')
        .toString();
    final total = model.downloadBytes;
    final stall =
        Zone.current[#tinyasrStallTimeout] as Duration? ??
        const Duration(seconds: 30);

    for (var attempt = 0; attempt < 2; attempt++) {
      job.check();
      var partial = _partials[model.name] ?? Uint8List(0);
      if (partial.length > total) partial = Uint8List(0);
      final received0 = partial.length;
      final controller = AbortControllerJS.create();
      var lastChunkAt = DateTime.now();
      final timer = Timer.periodic(const Duration(milliseconds: 200), (_) {
        try {
          job.check();
          if (DateTime.now().difference(lastChunkAt) > stall) {
            controller.abort();
          }
        } on Object {
          controller.abort();
        }
      });
      try {
        final response = await fetchResponse(
          url,
          headers: {
            'accept-encoding': 'identity',
            if (received0 > 0) 'range': 'bytes=$received0-',
          },
          signal: controller.signal,
        );
        final status = response.status;
        final headersObj = response['headers'] as JSObject?;
        String? headerValue(String name) =>
            headersObj?.callMethod<JSString?>('get'.toJS, name.toJS)?.toDart;

        if (status == 416) {
          _partials.remove(model.name);
          continue;
        }
        var received = received0;
        final builder = BytesBuilder(copy: false)..add(partial);
        if (status == 200) {
          received = 0;
          builder.clear();
        } else if (status == 206) {
          final range = headerValue('content-range');
          if (!(range?.startsWith('bytes $received0-') ?? false)) {
            _partials.remove(model.name);
            continue;
          }
        } else {
          throw TinyAsrException('HTTP $status for $url');
        }

        final reader = response.body.getReader();
        try {
          while (true) {
            final raw =
                await (reader.callMethod('read'.toJS) as JSPromise).toDart;
            final item = raw as JSObject;
            if ((item['done'] as JSBoolean).toDart) break;
            lastChunkAt = DateTime.now();
            final chunk = (item['value'] as JSUint8Array).toDart;
            received += chunk.length;
            if (received > total) {
              throw TinyAsrException('$url is larger than $total bytes');
            }
            builder.add(chunk);
            job.report(received, total);
          }
        } catch (e) {
          _partials[model.name] = builder.takeBytes();
          job.check();
          rethrow;
        } finally {
          try {
            reader.callMethod<JSAny?>('releaseLock'.toJS);
          } on Object {
            // Already released.
          }
        }
        if (received < total) {
          _partials[model.name] = builder.takeBytes();
          throw TinyAsrException('$url ended early, at $received of $total');
        }
        return builder.takeBytes();
      } on TinyAsrException {
        rethrow;
      } on Object catch (e) {
        job.check();
        throw TinyAsrException('Download failed for $url: $e');
      } finally {
        timer.cancel();
      }
    }
    throw TinyAsrException('cannot download $url: bad range responses');
  }

  /// Imports a model from a fetchable URL or `blob:` object URL. `.gz` and
  /// uncompressed files are detected by content.
  Future<InstalledModel> import(String path) async {
    var bytes = await fetchBytes(path);
    if (bytes.length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) {
      bytes = await gunzipBytes(bytes, maxBytes: _maxUnpacked);
    } else if (bytes.length > _maxUnpacked) {
      throw const TinyAsrException('file is too large for a model');
    }
    final (kind, languages) = parseModelHeader(
      Uint8List.sublistView(bytes, 0, min(bytes.length, 65536)),
    );
    return _store(_importName(path, kind), bytes, kind, languages);
  }

  InstalledModel _store(
    String name,
    Uint8List bytes,
    ModelKind kind,
    List<String> languages,
  ) {
    final virtualPath = _virtualPath(_root, name);
    _webBytes[virtualPath] = bytes;
    final installed = InstalledModel(
      virtualPath,
      kind,
      List.unmodifiable(languages),
    );
    _webMeta[virtualPath] = installed;
    _persist(_root, name, bytes).ignore();
    return installed;
  }

  /// The model called [name] in memory or already hydrated from Cache Storage.
  InstalledModel? installed(String name) {
    if (!_isFileName(name)) return null;
    return _webMeta[_virtualPath(_root, name)];
  }

  /// Installed models in memory, sorted by path.
  List<InstalledModel> list() => [
    for (final entry in _webMeta.entries)
      if (entry.key.startsWith('$_root/') &&
          !entry.key.substring(_root.length + 1).contains('/'))
        entry.value,
  ]..sort((a, b) => a.path.compareTo(b.path));

  /// Deletes the model and any partial download of it.
  Future<void> delete(String name) async {
    if (!_isFileName(name)) throw TinyAsrException('bad model name: $name');
    final job = _jobs[name];
    if (job != null) {
      job.abort();
      await job.done.then((_) {}, onError: (_) {});
    }
    _partials.remove(name);
    final path = _virtualPath(_root, name);
    _webBytes.remove(path);
    _webMeta.remove(path);
    final cache = await _openCache();
    if (cache != null) {
      try {
        await cache.delete(_cacheKey(_root, name).toJS).toDart;
      } catch (_) {
        // Best effort.
      }
    }
  }
}

String _trimSlash(String dir) =>
    dir.endsWith('/') ? dir.substring(0, dir.length - 1) : dir;

const _maxUnpacked = 512 * 1024 * 1024;

class _WebJob {
  final waiters = <_WebWaiter>{};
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

  void check() {
    for (final w in waiters.toList()) {
      if (w.cancel?.isCancelled ?? false) {
        waiters.remove(w);
        if (!w.result.isCompleted) {
          w.result.completeError(const CancelledException());
        }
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
      if (!w.result.isCompleted) {
        w.result.completeError(const CancelledException());
      }
    }
    waiters.clear();
  }
}

class _WebWaiter {
  _WebWaiter(this.onProgress, this.cancel);

  final void Function(int received, int total)? onProgress;
  final CancelToken? cancel;
  final result = Completer<InstalledModel>();
}

bool _isFileName(String name) {
  if (name.isEmpty ||
      name == '.' ||
      name == '..' ||
      name.endsWith('.') ||
      name.endsWith(' ') ||
      RegExp(r'[/\\\x00]').hasMatch(name)) {
    return false;
  }
  final stem = name.split('.').first.toUpperCase();
  return !RegExp(r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$').hasMatch(stem);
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
      final clean = source.split('?').first;
      var name = clean.substring(
        max(clean.lastIndexOf('/'), clean.lastIndexOf(r'\')) + 1,
      );
      if (name.endsWith('.gz')) name = name.substring(0, name.length - 3);
      name = name.replaceFirst(RegExp(r'^\.+'), '').replaceAll(r'\', '_');
      if (name.isEmpty || !_isFileName(name)) return 'model.tzf';
      return name.endsWith('.tzf') ? name : '$name.tzf';
  }
}
