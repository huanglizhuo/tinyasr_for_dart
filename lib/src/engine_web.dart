import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'audio.dart';
import 'model_store_web.dart' show resolveWebModelBytes;
import 'release_info.dart';
import 'types.dart';
import 'web_interop.dart';

const _chunk = 10 * sampleRate;
const _disposed = TinyAsrException('Already disposed');

/// WASM build URLs tried in order by the Web Worker (relaxed SIMD first, with
/// the package-bundled Flutter asset and the GitHub release as fallbacks).
List<String> defaultWasmUrls(String? wasmUrl) => [
  for (final url in [
    if (wasmUrl != null)
      wasmUrl
    else ...[
      'assets/packages/tinyasr_for_dart/assets/web/tinyasr-relaxed.wasm',
      'assets/packages/tinyasr_for_dart/assets/web/tinyasr.wasm',
      'https://github.com/$releaseRepo/releases/download/'
          'v$packageVersion/tinyasr-relaxed.wasm',
      'https://github.com/$releaseRepo/releases/download/'
          'v$packageVersion/tinyasr.wasm',
    ],
  ])
    absoluteUrl(url),
];

int? _loadedVersion;

/// A loaded speech model running WebAssembly in a dedicated Web Worker.
///
/// On Web, [modelPath], [vadPath] and [paragraphModelPath] are URLs fetchable
/// by the browser (including relative asset paths and `blob:` URLs), or the
/// virtual paths returned by the Web ModelStore's download/import methods.
class TinyAsr {
  TinyAsr._(this._worker, this._languages);

  final WebWorkerClient _worker;
  final List<String> _languages;
  final _streams = <SpeechStream>{};
  Future<void> _lastTranscription = Future.value();
  Future<void>? _disposing;

  /// Loads a speech model with VAD and optional paragraph model. On Web these
  /// are fetched as bytes and copied into WebAssembly memory, and inference
  /// runs single-threaded in a dedicated Web Worker.
  static Future<TinyAsr> load({
    required String modelPath,
    required String vadPath,
    String? paragraphModelPath,
    int? threads,
    String? wasmUrl,
  }) async {
    if (threads != null && threads < 1) {
      throw ArgumentError.value(threads, 'threads', 'must be at least 1');
    }
    final worker = WebWorkerClient.spawn();
    try {
      final model = await resolveWebModelBytes(modelPath);
      final vad = await resolveWebModelBytes(vadPath);
      final para = paragraphModelPath == null
          ? null
          : await resolveWebModelBytes(paragraphModelPath);
      final raw =
          await worker.call(
                'initAsr',
                args: {'wasmUrls': defaultWasmUrls(wasmUrl)},
                files: [model, vad, ?para],
              )
              as String;
      final decoded = jsonDecode(raw) as Map<String, Object?>;
      _loadedVersion = (decoded['version'] as num).toInt();
      final languages = [
        for (final l in (decoded['languages'] as List).cast<Object?>()) '$l',
      ];
      return TinyAsr._(worker, List.unmodifiable(languages));
    } catch (_) {
      await worker.close();
      rethrow;
    }
  }

  /// Version of the WebAssembly library. On Web, a model must have been
  /// loaded first so the worker has read the version out of the module.
  static int get engineVersion {
    final v = _loadedVersion;
    if (v == null) {
      throw StateError('On Web, load a TinyAsr model before engineVersion');
    }
    return v;
  }

  /// The codes the model accepts as `language`.
  List<String> get languages => _languages;

  /// Recognizes a whole recording in one [language].
  Future<List<Word>> transcribe(
    Float32List samples, {
    required String language,
    int beam = 0,
    SpeechContext? context,
    void Function(double progress, List<Word> words)? onProgress,
    CancelToken? cancel,
  }) async {
    RangeError.checkNotNegative(beam, 'beam');
    _checkAlive();
    final previous = _lastTranscription;
    final turn = Completer<void>();
    _lastTranscription = turn.future;
    try {
      await previous;
      _checkAlive();
      cancel?.throwIfCancelled();
      final file =
          await _worker.call(
                'newFile',
                args: {
                  'language': language,
                  'beam': beam,
                  'context': _contextMap(context),
                  'contextScore': context?.score ?? 0,
                },
              )
              as int;
      try {
        final words = <Word>[];
        var progress = 0.0;
        var start = 0;
        var last = false;
        while (!last) {
          _checkAlive();
          cancel?.throwIfCancelled();
          final end = min(start + _chunk, samples.length);
          last = end == samples.length;
          final raw =
              await _worker.call(
                    'pushFile',
                    args: {'id': file, 'last': last},
                    pcm: Float32List.sublistView(samples, start, end),
                  )
                  as String;
          _checkAlive();
          final map = jsonDecode(raw) as Map<String, Object?>;
          final found = _words(map['words']);
          words.addAll(found);
          final position = (map['position'] as num).toDouble();
          progress = last
              ? 1
              : max(progress, min(1, position * sampleRate / samples.length));
          onProgress?.call(progress, found);
          start = end;
        }
        return words;
      } finally {
        if (_disposing == null) {
          _worker.call('freeFile', args: {'id': file}).ignore();
        }
      }
    } finally {
      turn.complete();
    }
  }

  /// Starts live recognition in one [language]. Several streams of one model
  /// run concurrently in the worker, queued with bounded backpressure.
  Future<SpeechStream> startStream({
    required String language,
    int beam = 0,
    bool lowCpu = false,
    SpeechContext? context,
  }) async {
    RangeError.checkNotNegative(beam, 'beam');
    _checkAlive();
    final id =
        await _worker.call(
              'newSession',
              args: {
                'language': language,
                'beam': beam,
                'lowCpu': lowCpu,
                'context': _contextMap(context),
                'contextScore': context?.score ?? 0,
              },
            )
            as int;
    _checkAlive();
    final stream = SpeechStream._(this, id);
    _streams.add(stream);
    return stream;
  }

  /// Frees the model and terminates its Web Worker, reclaiming all WebAssembly
  /// memory. Running streams and transcriptions end with [TinyAsrException].
  Future<void> dispose() {
    if (_disposing != null) return _disposing!;
    final done = _disposing = _worker.close();
    _abortStreams(_disposed);
    return done;
  }

  void _checkAlive() {
    if (_disposing != null) throw _disposed;
  }

  void _abortStreams(TinyAsrException error) {
    for (final stream in _streams.toList()) {
      stream._abort(error);
    }
  }
}

Map<String, Object?>? _contextMap(SpeechContext? context) => context == null
    ? null
    : {
        'title': context.title,
        'description': context.description,
        'caption': context.caption,
      };

Duration _time(Object? seconds) =>
    Duration(microseconds: ((seconds as num) * 1e6).round());

List<Word> _words(Object? list) => [
  for (final w in (list as List? ?? const []).cast<Map<String, Object?>>())
    Word(
      w['text'] as String,
      _time(w['start']),
      _time(w['end']),
      join: w['join'] == true,
    ),
];

List<SpeechEvent> _parseEvents(String? json) {
  if (json == null) return const [];
  return [
    for (final e in (jsonDecode(json) as List).cast<Map<String, Object?>>())
      ...switch (e['type']) {
        'commit' => [WordsCommitted(_words(e['words']))],
        'replace' => [WordsReplaced(_words(e['words']))],
        'partial' => [
          WordsPartial([..._words(e['open']), ..._words(e['tail'])]),
        ],
        'eou' => [SpeechPause(_time(e['at']), (e['p'] as num).toDouble())],
        _ => const <SpeechEvent>[],
      },
  ];
}

/// Live recognition on Web, backed by a dedicated Web Worker.
class SpeechStream {
  SpeechStream._(this._model, this._id);

  final TinyAsr _model;
  final int _id;
  final _events = StreamController<SpeechEvent>();
  final _queue = ListQueue<Float32List>();
  var _inFlight = 0;
  var _cancelled = false;
  Completer<void>? _idle;
  Future<void>? _done;
  TinyAsrException? _failure;

  /// Closes after [finish] or [cancel]. Single subscription; events are
  /// buffered until it is listened to.
  Stream<SpeechEvent> get events => _events.stream;

  /// Adds audio, in pieces of any size. Buffers locally when the recognizer
  /// is behind so memory and cancel latency stay bounded on `cancel`.
  void add(Float32List samples) {
    _model._checkAlive();
    if (_failure != null) throw _failure!;
    if (_done != null || _cancelled) {
      throw StateError('add() after finish() or cancel()');
    }
    _queue.add(Float32List.fromList(samples));
    _drain();
  }

  /// Recognizes the audio still pending; completes after the last event.
  Future<void> finish() {
    if (_failure != null) return Future.error(_failure!);
    return _done ??= _finish();
  }

  /// Stops without recognizing the rest, discarding locally queued audio.
  Future<void> cancel() {
    if (_events.isClosed) return Future.value();
    _cancelled = true;
    _queue.clear();
    _wake();
    _close();
    return _done ??= _free();
  }

  void _drain() {
    while (!_cancelled &&
        _failure == null &&
        _inFlight < 1 &&
        _queue.isNotEmpty) {
      final samples = _queue.removeFirst();
      _inFlight++;
      _model._worker
          .call('pushSession', args: {'id': _id}, pcm: samples)
          .then(
            (raw) {
              _inFlight--;
              _emit(_parseEvents(raw as String?));
              _drain();
            },
            onError: (Object e) {
              _inFlight--;
              _abort(e is TinyAsrException ? e : TinyAsrException('$e'));
            },
          );
    }
    if (_queue.isEmpty && _inFlight == 0) _wake();
  }

  void _wake() {
    final idle = _idle;
    _idle = null;
    idle?.complete();
  }

  Future<void> _finish() async {
    try {
      while (!_cancelled && _failure == null) {
        if (_queue.isEmpty && _inFlight == 0) break;
        final idle = _idle = Completer<void>();
        await idle.future;
      }
      if (_failure != null) throw _failure!;
      if (_cancelled) {
        await _free();
        return;
      }
      final raw = await _model._worker.call('finishSession', args: {'id': _id});
      if (_failure != null) throw _failure!;
      _emit(_parseEvents(raw as String?));
      _close();
    } catch (e) {
      final error = e is TinyAsrException ? e : TinyAsrException('$e');
      _abort(error);
      throw error;
    }
  }

  Future<void> _free() async {
    if (_model._disposing != null) return;
    try {
      await _model._worker.call('freeSession', args: {'id': _id});
    } catch (_) {
      // The worker is gone, and its memory with it.
    }
  }

  void _emit(List<SpeechEvent> events) {
    if (!_events.isClosed) events.forEach(_events.add);
  }

  void _close() {
    if (_events.isClosed) return;
    _model._streams.remove(this);
    _events.close();
  }

  void _abort(TinyAsrException error) {
    _queue.clear();
    if (_failure != null) {
      _wake();
      return;
    }
    _failure = error;
    _wake();
    if (!_events.isClosed) {
      _events.addError(error);
      _close();
    }
    _free();
  }
}

/// Finds the language spoken in a recording on Web via a Web Worker.
class LanguageDetector {
  LanguageDetector._(this._worker, this._languages);

  final WebWorkerClient _worker;
  final List<String> _languages;
  Future<void>? _disposing;

  /// [modelPath] is tinylid.bin and [vadPath] silero_vad.onnx, resolved like
  /// [TinyAsr.load] paths. [threads] is validated but WebAssembly runs on one
  /// worker thread per detector.
  static Future<LanguageDetector> load({
    required String modelPath,
    required String vadPath,
    int? threads,
    String? wasmUrl,
  }) async {
    if (threads != null && threads < 1) {
      throw ArgumentError.value(threads, 'threads', 'must be at least 1');
    }
    final worker = WebWorkerClient.spawn();
    try {
      final model = await resolveWebModelBytes(modelPath);
      final vad = await resolveWebModelBytes(vadPath);
      final raw =
          await worker.call(
                'initDetector',
                args: {'wasmUrls': defaultWasmUrls(wasmUrl)},
                files: [model, vad],
              )
              as String;
      final languages = [
        for (final l in (jsonDecode(raw) as List).cast<Object?>()) '$l',
      ];
      return LanguageDetector._(worker, List.unmodifiable(languages));
    } catch (_) {
      await worker.close();
      rethrow;
    }
  }

  /// Every language the detector knows.
  List<String> get languages => _languages;

  /// The likeliest of [candidates], or null when there is no speech. Only the
  /// first 60 seconds are read; a minute from the start is enough.
  Future<DetectedLanguage?> detect(
    Float32List samples, {
    List<String>? candidates,
  }) async {
    if (_disposing != null) throw _disposed;
    if (candidates != null && candidates.isEmpty) {
      throw ArgumentError.value(candidates, 'candidates', 'must not be empty');
    }
    final capped = samples.length > sampleRate * 60
        ? Float32List.sublistView(samples, 0, sampleRate * 60)
        : samples;
    final raw =
        await _worker.call(
              'detect',
              args: {'candidates': candidates?.join(',')},
              pcm: capped,
            )
            as String;
    final decoded = jsonDecode(raw) as Map<String, Object?>?;
    if (decoded == null) return null;
    return DetectedLanguage(
      decoded['code'] as String,
      (decoded['probability'] as num).toDouble(),
    );
  }

  Future<void> dispose() => _disposing ??= _worker.close();
}
