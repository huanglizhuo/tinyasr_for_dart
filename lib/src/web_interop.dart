import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'types.dart';
import 'web_worker_js.dart';

@JS('Blob')
extension type BlobJS._(JSObject _) implements JSObject {
  external factory BlobJS.create(JSArray parts, JSObject options);
  external JSObject stream();
}

@JS('Worker')
extension type WorkerJS._(JSObject _) implements JSObject {
  external factory WorkerJS.create(String url);
  external void postMessage(JSObject message, JSArray transfer);
  external set onmessage(JSFunction handler);
  external set onerror(JSFunction handler);
  external void terminate();
}

@JS('URL')
extension type UrlJS._(JSObject _) implements JSObject {
  external factory UrlJS.parse(String url, [String? base]);
  external String get href;
}

@JS('URL.createObjectURL')
external String createObjectUrl(BlobJS blob);

@JS('URL.revokeObjectURL')
external void revokeObjectUrl(String url);

@JS('fetch')
external JSPromise<ResponseJS> fetchJs(JSString url, [JSObject? init]);

@JS('Response')
extension type ResponseJS._(JSObject _) implements JSObject {
  external factory ResponseJS.create(JSObject body, [JSObject? init]);
  external bool get ok;
  external int get status;
  external JSObject get body;
  external JSPromise<JSArrayBuffer> arrayBuffer();
}

extension StreamJsExt on JSObject {
  external JSObject pipeThrough(JSObject transform);
  external JSObject getReader();
}

@JS('DecompressionStream')
extension type DecompressionStreamJS._(JSObject _) implements JSObject {
  external factory DecompressionStreamJS.create(String format);
}

@JS('AbortController')
extension type AbortControllerJS._(JSObject _) implements JSObject {
  external factory AbortControllerJS.create();
  external JSObject get signal;
  external void abort();
}

String absoluteUrl(String url) {
  final doc = globalContext['document'] as JSObject?;
  final base = doc?['baseURI'] as JSString?;
  return UrlJS.parse(url, base?.toDart).href;
}

JSObject jsObject([Map<String, Object?> entries = const {}]) {
  final out = JSObject();
  for (final MapEntry(:key, :value) in entries.entries) {
    out[key] = switch (value) {
      null => null,
      String s => s.toJS,
      int i => i.toJS,
      double d => d.toJS,
      bool b => b.toJS,
      JSObject o => o,
      _ => throw ArgumentError.value(value, key),
    };
  }
  return out;
}

Future<ResponseJS> fetchResponse(
  String url, {
  Map<String, String>? headers,
  JSAny? signal,
}) async {
  final headersObj = headers != null && headers.isNotEmpty
      ? jsObject({for (final e in headers.entries) e.key: e.value})
      : null;
  final init = jsObject({'headers': ?headersObj, 'signal': ?signal});
  try {
    final response = await fetchJs(url.toJS, init).toDart;
    return response;
  } catch (e) {
    throw TinyAsrException('Fetch failed for $url: $e');
  }
}

Future<Uint8List> fetchBytes(String url) async {
  final response = await fetchResponse(url);
  if (!response.ok) {
    throw TinyAsrException('Cannot load $url: HTTP ${response.status}');
  }
  final buffer = await response.arrayBuffer().toDart;
  return buffer.toDart.asUint8List();
}

/// Browser-native streaming gunzip; rejects truncated streams and enforces
/// [maxBytes] while reading rather than after allocating the whole output.
Future<Uint8List> gunzipBytes(Uint8List gz, {int? maxBytes}) async {
  final blob = BlobJS.create(
    <JSAny>[Uint8List.fromList(gz).toJS].toJS,
    jsObject({'type': 'application/octet-stream'}),
  );
  try {
    final stream = blob.stream().pipeThrough(
      DecompressionStreamJS.create('gzip'),
    );
    final reader = stream.getReader();
    final chunks = <Uint8List>[];
    var total = 0;
    try {
      while (true) {
        final promise = reader.callMethod<JSPromise<JSObject>>('read'.toJS);
        final result = await promise.toDart;
        if ((result['done'] as JSBoolean).toDart) break;
        final part = (result['value'] as JSUint8Array).toDart;
        total += part.length;
        if (maxBytes != null && total > maxBytes) {
          throw const TinyAsrException(
            'unpacked file is too large for a model',
          );
        }
        chunks.add(part);
      }
    } finally {
      try {
        reader.callMethod<JSAny?>('cancel'.toJS);
        reader.callMethod<JSAny?>('releaseLock'.toJS);
      } on Object {
        // The stream already ended or failed.
      }
    }
    final out = Uint8List(total);
    var at = 0;
    for (final chunk in chunks) {
      out.setAll(at, chunk);
      at += chunk.length;
    }
    return out;
  } catch (e) {
    if (e is TinyAsrException) rethrow;
    throw TinyAsrException('damaged gzip file: $e');
  }
}

/// Dedicated Web Worker client speaking one JSON header plus optional binary
/// payloads per request. All binary payloads are copied before transferring
/// so caller buffers are never detached.
class WebWorkerClient {
  WebWorkerClient._(this._worker, this._blobUrl) {
    _worker.onmessage = (JSObject event) {
      final data = event['data'] as JSObject?;
      if (data == null) return;
      final id = (data['id'] as JSNumber?)?.toDartInt;
      if (id == null) return;
      final waiter = _pending.remove(id);
      if (waiter == null) return;
      final error = data['error'];
      final errorStr = error != null && error.isA<JSString>()
          ? (error as JSString).toDart
          : null;
      if (errorStr != null && errorStr.isNotEmpty) {
        waiter.completeError(TinyAsrException(errorStr));
      } else {
        final result = data['result'];
        waiter.complete(switch (result) {
          null => null,
          _ when result.isA<JSString>() => (result as JSString).toDart,
          _ when result.isA<JSNumber>() => (result as JSNumber).toDartInt,
          _ => null,
        });
      }
    }.toJS;
    _worker.onerror = (JSObject _) {
      if (!_closed) {
        _closed = true;
        _worker.terminate();
        _failAll('The recognizer web worker failed unexpectedly');
      }
    }.toJS;
  }

  final WorkerJS _worker;
  final String _blobUrl;
  final _pending = <int, Completer<Object?>>{};
  var _nextId = 0;
  var _closed = false;
  Future<void>? _closing;

  static WebWorkerClient spawn() {
    final options = jsObject({'type': 'application/javascript'});
    final blob = BlobJS.create(<JSAny>[webWorkerScript.toJS].toJS, options);
    final url = createObjectUrl(blob);
    try {
      return WebWorkerClient._(WorkerJS.create(url), url);
    } catch (e) {
      revokeObjectUrl(url);
      throw TinyAsrException('Could not start web worker: $e');
    }
  }

  Future<Object?> call(
    String op, {
    Map<String, Object?> args = const {},
    List<Uint8List> files = const [],
    Float32List? pcm,
  }) {
    if (_closed) {
      return Future.error(const TinyAsrException('Already disposed'));
    }
    return _send(op, args, files, pcm);
  }

  Future<Object?> _send(
    String op,
    Map<String, Object?> args,
    List<Uint8List> files,
    Float32List? pcm,
  ) {
    final id = _nextId++;
    final waiter = Completer<Object?>();
    _pending[id] = waiter;
    final jsFiles = [for (final b in files) Uint8List.fromList(b).toJS];
    final msg = jsObject({'id': id, 'op': op, 'args': jsonEncode(args)});
    msg['files'] = jsFiles.toJS;
    final transfer = <JSAny>[
      for (final f in jsFiles) f['buffer'] as JSArrayBuffer,
    ];
    if (pcm != null) {
      final jsPcm = Float32List.fromList(pcm).toJS;
      msg['pcm'] = jsPcm;
      transfer.add(jsPcm['buffer'] as JSArrayBuffer);
    }
    try {
      _worker.postMessage(msg, transfer.toJS);
    } catch (e) {
      _pending.remove(id);
      waiter.completeError(TinyAsrException('Web worker message failed: $e'));
    }
    return waiter.future;
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    if (!_closed) {
      try {
        await _send(
          'dispose',
          const {},
          const [],
          null,
        ).timeout(const Duration(seconds: 5));
      } catch (_) {
        // Worker died or is stuck; terminating below reclaims its WASM memory.
      }
    }
    _closed = true;
    _terminate();
  }

  void _terminate() {
    _worker.terminate();
    revokeObjectUrl(_blobUrl);
    _failAll('Already disposed');
  }

  void _failAll(String message) {
    final error = TinyAsrException(message);
    for (final waiter in _pending.values) {
      if (!waiter.isCompleted) waiter.completeError(error);
    }
    _pending.clear();
  }
}
