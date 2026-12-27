import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import 'audio.dart';
import 'engine_worker.dart';
import 'ffi/bindings.g.dart';
import 'types.dart';

/// Audio per request of [TinyAsr.transcribe]: the step of progress and
/// cancellation.
const _chunk = 10 * sampleRate;

const _disposed = TinyAsrException('Already disposed');

/// A loaded speech model. Recognition runs on a background isolate, one call
/// at a time: later calls wait for the earlier ones.
///
/// All audio is 16 kHz mono in [-1, 1]; see `decodeWav` and `pcm16ToFloat`.
class TinyAsr {
  TinyAsr._(this._worker, this._languages) {
    _worker.onDeath = () => _abortStreams(
      const TinyAsrException('The recognizer isolate ended unexpectedly'),
    );
  }

  final Worker<SpeechState> _worker;
  final List<String> _languages;
  final _streams = <SpeechStream>{};
  Future<void> _lastTranscription = Future.value();
  Future<void>? _disposing;

  /// Loads a speech model (.tzf) with the VAD model (silero_vad.onnx) and
  /// optionally the paragraph model (tinypar.tpar), all uncompressed files.
  /// [threads] defaults to the number of performance cores.
  /// Throws [TinyAsrException] with the reason when a file is unusable.
  static Future<TinyAsr> load({
    required String modelPath,
    required String vadPath,
    String? paragraphModelPath,
    int? threads,
  }) async {
    if (threads != null && threads < 1) {
      throw ArgumentError.value(threads, 'threads', 'must be at least 1');
    }
    final worker = await Worker.spawn(SpeechState.new);
    try {
      final languages = await worker.call(
        _load(modelPath, vadPath, paragraphModelPath, threads),
      );
      return TinyAsr._(worker, List.unmodifiable(languages));
    } catch (_) {
      await worker.close();
      rethrow;
    }
  }

  /// Version of the native library. The first call loads the native library
  /// synchronously, so prefer calling [TinyAsr.load] before user interaction.
  static int get engineVersion => tinyasr_version();

  /// The codes the model accepts as `language`.
  List<String> get languages => _languages;

  /// Recognizes a whole recording in one [language].
  ///
  /// [beam]: 0 is the default width (4), 1 the fastest.
  /// [onProgress] gets the fraction done and the words found since the last
  /// call.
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
      final file = await _worker.call(_newFile(language, beam, context));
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
          final (found, position) = await _worker.call(
            _pushFile(file, samples.sublist(start, end), last),
          );
          _checkAlive();
          words.addAll(found);
          progress = last
              ? 1
              : max(progress, min(1, position * sampleRate / samples.length));
          onProgress?.call(progress, found);
          start = end;
        }
        return words;
      } finally {
        // Disposing frees every file anyway.
        if (_disposing == null) {
          _worker.call(_freeFile(file)).ignore();
        }
      }
    } finally {
      turn.complete();
    }
  }

  /// Starts live recognition in one [language]. Several streams of one
  /// model may run at the same time, and next to [transcribe].
  /// [lowCpu] trades accuracy of the partial words for less work.
  Future<SpeechStream> startStream({
    required String language,
    int beam = 0,
    bool lowCpu = false,
    SpeechContext? context,
  }) async {
    RangeError.checkNotNegative(beam, 'beam');
    _checkAlive();
    final id = await _worker.call(_newSession(language, beam, lowCpu, context));
    _checkAlive();
    final stream = SpeechStream._(this, id);
    _streams.add(stream);
    return stream;
  }

  /// Frees the model. Running streams and transcriptions end with a
  /// [TinyAsrException]. Safe to call twice.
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

/// Live recognition, from [TinyAsr.startStream].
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

  /// Adds audio, in pieces of any size. At most one chunk runs in the worker
  /// at a time; audio fed faster than recognition is buffered locally and
  /// discarded by [cancel], keeping cancel latency bounded.
  void add(Float32List samples) {
    _model._checkAlive();
    if (_failure != null) throw _failure!;
    if (_done != null || _cancelled) {
      throw StateError('add() after finish() or cancel()');
    }
    // A copy: sending a view would send its whole buffer.
    _queue.add(Float32List.fromList(samples));
    _drain();
  }

  /// Recognizes the audio still pending; completes after the last event has
  /// been sent.
  Future<void> finish() {
    if (_failure != null) return Future.error(_failure!);
    return _done ??= _finish();
  }

  /// Stops without recognizing the rest.
  Future<void> cancel() {
    if (_events.isClosed) return Future.value();
    _cancelled = true;
    _queue.clear();
    _wake();
    _close();
    // While finishing the last pass, the session is freed by that request.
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
          .call(_pushSession(_id, samples))
          .then(
            (events) {
              _inFlight--;
              _emit(events);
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
      final events = await _model._worker.call(_finishSession(_id));
      if (_failure != null) throw _failure!;
      _emit(events);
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
      await _model._worker.call(_freeSession(_id));
    } catch (_) {
      // The isolate is gone, and the session with it.
    }
  }

  void _emit(List<SpeechEvent> events) {
    if (!_events.isClosed) events.forEach(_events.add);
  }

  void _close() {
    if (_events.isClosed) return;
    _model._streams.remove(this);
    // Not awaited: it completes only once someone listens.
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

/// Finds the language spoken in a recording, to choose the `language` and the
/// model of a recognition. Runs on its own background isolate.
class LanguageDetector {
  LanguageDetector._(this._worker, this._languages);

  final Worker<DetectorState> _worker;
  final List<String> _languages;
  Future<void>? _disposing;

  /// [modelPath] is tinylid.bin, [vadPath] silero_vad.onnx.
  static Future<LanguageDetector> load({
    required String modelPath,
    required String vadPath,
    int? threads,
  }) async {
    if (threads != null && threads < 1) {
      throw ArgumentError.value(threads, 'threads', 'must be at least 1');
    }
    final worker = await Worker.spawn(DetectorState.new);
    try {
      final languages = await worker.call(
        _loadDetector(modelPath, vadPath, threads),
      );
      return LanguageDetector._(worker, List.unmodifiable(languages));
    } catch (_) {
      await worker.close();
      rethrow;
    }
  }

  /// Every language the detector knows.
  List<String> get languages => _languages;

  /// The likeliest of [candidates] (by default: of [languages]), or null when
  /// there is no speech. Only the first 60 seconds are read: a minute from the
  /// start of a recording is enough, and bounds VAD work and memory.
  Future<DetectedLanguage?> detect(
    Float32List samples, {
    List<String>? candidates,
  }) async {
    if (_disposing != null) throw _disposed;
    // The C library reads an empty list as "every language".
    if (candidates != null && candidates.isEmpty) {
      throw ArgumentError.value(candidates, 'candidates', 'must not be empty');
    }
    return _worker.call(_detect(samples, candidates?.join(',')));
  }

  Future<void> dispose() => _disposing ??= _worker.close();
}

// The operations sent to the worker isolates. Top-level, so that each closure
// captures its arguments and nothing else.

List<String> Function(SpeechState) _load(
  String model,
  String vad,
  String? paragraph,
  int? threads,
) =>
    (s) => s.load(model, vad, paragraph, threads);

int Function(SpeechState) _newFile(
  String language,
  int beam,
  SpeechContext? context,
) =>
    (s) => s.newFile(language, beam, context);

(List<Word>, double) Function(SpeechState) _pushFile(
  int id,
  Float32List samples,
  bool last,
) =>
    (s) => s.pushFile(id, samples, last);

void Function(SpeechState) _freeFile(int id) =>
    (s) => s.freeFile(id);

int Function(SpeechState) _newSession(
  String language,
  int beam,
  bool lowCpu,
  SpeechContext? context,
) =>
    (s) => s.newSession(language, beam, lowCpu, context);

List<SpeechEvent> Function(SpeechState) _pushSession(
  int id,
  Float32List samples,
) =>
    (s) => s.pushSession(id, samples);

List<SpeechEvent> Function(SpeechState) _finishSession(int id) =>
    (s) => s.finishSession(id);

void Function(SpeechState) _freeSession(int id) =>
    (s) => s.freeSession(id);

List<String> Function(DetectorState) _loadDetector(
  String model,
  String vad,
  int? threads,
) =>
    (s) => s.load(model, vad, threads);

DetectedLanguage? Function(DetectorState) _detect(
  Float32List samples,
  String? candidates,
) =>
    (s) => s.detect(samples, candidates);
