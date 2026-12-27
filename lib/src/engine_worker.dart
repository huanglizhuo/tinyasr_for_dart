/// The background isolate behind `TinyAsr` and `LanguageDetector`, and the
/// native state it owns. No native pointer ever leaves it.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'audio.dart';
import 'ffi/bindings.g.dart';
import 'types.dart';

/// State living on a worker isolate; [dispose] frees its native memory.
abstract interface class WorkerState {
  void dispose();
}

/// A long-lived isolate that runs operations on its state one at a time, in
/// the order they were sent.
class Worker<S extends WorkerState> {
  Worker._();

  final _port = ReceivePort();
  final _ready = Completer<SendPort>();
  final _exited = Completer<void>();
  final _pending = <int, Completer<Object?>>{};
  late final SendPort _send;
  int _nextId = 0;
  bool _closed = false;
  String _crash = '';

  /// Called when the isolate ends without [close].
  void Function()? onDeath;

  /// [create] runs on the new isolate; pass a constructor or top-level
  /// function.
  static Future<Worker<S>> spawn<S extends WorkerState>(
    S Function() create,
  ) async {
    final worker = Worker<S>._();
    worker._port.listen(worker._receive);
    try {
      await Isolate.spawn(
        _main<S>,
        (worker._port.sendPort, create),
        onExit: worker._port.sendPort,
        onError: worker._port.sendPort,
      );
    } catch (_) {
      worker._port.close();
      rethrow;
    }
    worker._send = await worker._ready.future;
    return worker;
  }

  /// Runs [op] on the isolate. [op] is sent there, so it must capture only
  /// sendable values: build it in a top-level function.
  Future<R> call<R>(R Function(S state) op) {
    if (_closed) return Future.error(_gone());
    final id = _nextId++;
    _send.send((id, op));
    final done = _pending[id] = Completer<Object?>();
    return done.future.then((value) => value as R);
  }

  /// Disposes the state after the operations already sent, then ends the
  /// isolate.
  Future<void> close() {
    if (!_closed) {
      _closed = true;
      _send.send(null);
    }
    return _exited.future;
  }

  TinyAsrException _gone() => TinyAsrException(
    _crash.isEmpty
        ? 'The recognizer is disposed or its isolate ended'
        : 'The recognizer isolate failed: $_crash',
  );

  void _receive(Object? message) {
    switch (message) {
      case SendPort port:
        _ready.complete(port);
      case (int id, Object? value, TinyAsrException? error):
        final done = _pending.remove(id);
        error == null ? done?.complete(value) : done?.completeError(error);
      case [Object? error, _]: // uncaught error; the exit message follows
        _crash = '$error';
      case null: // the isolate exited
        final crashed = !_closed;
        _closed = true;
        _port.close();
        if (!_ready.isCompleted) _ready.completeError(_gone());
        for (final done in _pending.values) {
          done.completeError(_gone());
        }
        _pending.clear();
        if (crashed) onDeath?.call();
        _exited.complete();
    }
  }

  static void _main<S extends WorkerState>((SendPort, S Function()) args) {
    final (reply, create) = args;
    final state = create();
    final port = ReceivePort();
    port.listen((message) {
      if (message case (int id, Function op)) {
        try {
          reply.send((id, (op as Object? Function(S))(state), null));
        } catch (e) {
          final error = e is TinyAsrException ? e : TinyAsrException('$e');
          reply.send((id, null, error));
        }
      } else {
        state.dispose();
        port.close();
      }
    });
    reply.send(port.sendPort);
  }
}

const _errorSize = 512;

Pointer<Char> _string(String? value, Allocator allocator) =>
    value == null ? nullptr : value.toNativeUtf8(allocator: allocator).cast();

String _dart(Pointer<Char> value) => value.cast<Utf8>().toDartString();

Pointer<Float> _floats(Float32List samples, Allocator allocator) {
  final out = allocator<Float>(samples.length);
  out.asTypedList(samples.length).setAll(0, samples);
  return out;
}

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

/// Parses what session push / finish returned. The C string is only valid
/// until the next call on the session, so this copies it at once.
List<SpeechEvent> _events(Pointer<Char> json) {
  if (json == nullptr) return const [];
  return [
    for (final e
        in (jsonDecode(_dart(json)) as List).cast<Map<String, Object?>>())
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

/// The models of one `TinyAsr` with its sessions and file transcriptions.
class SpeechState implements WorkerState {
  Pointer<tinyasr_models> _models = nullptr;
  final _sessions = <int, Pointer<tinyasr_session>>{};
  final _files = <int, Pointer<tinyasr_file>>{};
  int _nextId = 0;

  /// Returns the model's languages.
  List<String> load(
    String modelPath,
    String vadPath,
    String? paragraphModelPath,
    int? threads,
  ) => using((arena) {
    tinyasr_version();
    final count = _threadCount(threads);
    final err = arena<Char>(_errorSize);
    _models = tinyasr_load_file(
      _string(modelPath, arena),
      _string(vadPath, arena),
      err,
      _errorSize,
    );
    if (_models == nullptr) throw TinyAsrException(_dart(err));
    // Both must happen before the first session or file.
    if (paragraphModelPath != null &&
        tinyasr_set_para_file(
              _models,
              _string(paragraphModelPath, arena),
              err,
              _errorSize,
            ) ==
            0) {
      throw TinyAsrException(_dart(err));
    }
    tinyasr_set_threads(_models, count);
    return [
      for (var i = 0; i < tinyasr_lang_count(_models); i++)
        _dart(tinyasr_lang(_models, i)),
    ];
  });

  int newFile(String language, int beam, SpeechContext? context) =>
      using((arena) {
        final err = arena<Char>(_errorSize);
        final file = tinyasr_file_new(
          _models,
          _string(language, arena),
          beam,
          err,
          _errorSize,
        );
        if (file == nullptr) throw TinyAsrException(_dart(err));
        if (context != null) {
          tinyasr_file_set_context(
            file,
            _string(context.title, arena),
            _string(context.description, arena),
            _string(context.caption, arena),
            context.score,
          );
        }
        _files[_nextId] = file;
        return _nextId++;
      });

  /// Feeds one chunk and returns the words that became ready, with the decoded
  /// position in seconds.
  (List<Word>, double) pushFile(int id, Float32List samples, bool last) =>
      using((arena) {
        final file = _files[id];
        if (file == null) {
          throw const TinyAsrException('Unknown or closed file/session');
        }
        if (samples.isNotEmpty) {
          tinyasr_file_push(file, _floats(samples, arena), samples.length);
        }
        if (last) tinyasr_file_finish(file);
        final words = <Word>[];
        for (
          var json = tinyasr_file_next(file);
          json != nullptr;
          json = tinyasr_file_next(file)
        ) {
          words.addAll(_words(jsonDecode(_dart(json))));
        }
        return (words, tinyasr_file_position(file));
      });

  void freeFile(int id) {
    final file = _files.remove(id);
    if (file != null) tinyasr_file_free(file);
  }

  int newSession(
    String language,
    int beam,
    bool lowCpu,
    SpeechContext? context,
  ) => using((arena) {
    final err = arena<Char>(_errorSize);
    final session = tinyasr_session_new(
      _models,
      _string(language, arena),
      nullptr,
      beam,
      lowCpu ? 1 : 0,
      err,
      _errorSize,
    );
    if (session == nullptr) throw TinyAsrException(_dart(err));
    if (context != null) {
      tinyasr_session_set_context(
        session,
        _string(context.title, arena),
        _string(context.description, arena),
        _string(context.caption, arena),
        context.score,
      );
    }
    _sessions[_nextId] = session;
    return _nextId++;
  });

  List<SpeechEvent> pushSession(int id, Float32List samples) => using((arena) {
    final session = _sessions[id];
    if (session == null) {
      throw const TinyAsrException('Unknown or closed file/session');
    }
    if (samples.isEmpty) return const [];
    return _events(
      tinyasr_session_push(session, _floats(samples, arena), samples.length),
    );
  });

  /// Also frees the session.
  List<SpeechEvent> finishSession(int id) {
    final session = _sessions[id];
    if (session == null) {
      throw const TinyAsrException('Unknown or closed file/session');
    }
    final events = _events(tinyasr_session_finish(session));
    freeSession(id);
    return events;
  }

  void freeSession(int id) {
    final session = _sessions.remove(id);
    if (session != null) tinyasr_session_free(session);
  }

  @override
  void dispose() {
    _sessions.values.forEach(tinyasr_session_free);
    _files.values.forEach(tinyasr_file_free);
    _sessions.clear();
    _files.clear();
    tinyasr_free(_models); // accepts NULL
    _models = nullptr;
  }
}

/// The model of one `LanguageDetector`.
class DetectorState implements WorkerState {
  Pointer<TinylidModel> _model = nullptr;

  /// Returns the languages the model knows.
  List<String> load(String modelPath, String vadPath, int? threads) {
    tinyasr_version();
    final count = _threadCount(threads);
    final Uint8List model, vad;
    try {
      model = File(modelPath).readAsBytesSync();
      vad = File(vadPath).readAsBytesSync();
    } on FileSystemException catch (e) {
      throw TinyAsrException('Cannot read ${e.path}: ${e.osError?.message}');
    }
    using((arena) {
      Pointer<Uint8> copy(Uint8List bytes) =>
          arena<Uint8>(bytes.length)
            ..asTypedList(bytes.length).setAll(0, bytes);
      _model = tinylid_load(copy(model), model.length);
      if (_model == nullptr) {
        throw TinyAsrException('Not a tinylid model: $modelPath');
      }
      if (tinylid_set_vad(_model, copy(vad), vad.length) != 0) {
        throw TinyAsrException('Not a Silero VAD model: $vadPath');
      }
    });
    tinylid_set_threads(_model, count);
    return [
      for (var i = 0; i < tinylid_num_languages(_model); i++)
        _dart(tinylid_language(_model, i)),
    ]..remove('nospeech');
  }

  DetectedLanguage? detect(Float32List samples, String? candidates) =>
      using((arena) {
        if (samples.isEmpty) return null;
        final audio = Float32List.sublistView(
          samples,
          0,
          min(samples.length, sampleRate * 60),
        );
        const size = 32;
        final language = arena<Char>(size);
        final probability = arena<Float>();
        final result = tinylid_detect(
          _model,
          _floats(audio, arena),
          audio.length,
          _string(candidates, arena),
          language,
          size,
          probability,
        );
        if (result < 0) {
          throw const TinyAsrException('Language detection failed');
        }
        return result == 0
            ? null
            : DetectedLanguage(_dart(language), probability.value);
      });

  @override
  void dispose() {
    if (_model != nullptr) tinylid_free(_model);
    _model = nullptr;
  }
}

/// [requested], or the number of performance cores.
int _threadCount(int? requested) {
  if (requested != null) {
    if (requested < 1) {
      throw ArgumentError.value(requested, 'threads', 'must be at least 1');
    }
    return requested;
  }
  if (Platform.isMacOS || Platform.isIOS) return _appleCores() ?? 2;
  if (Platform.isAndroid) return _androidBigCores() ?? 2;
  if (Platform.isLinux) {
    final big = _androidBigCores();
    if (big != null) return big;
  }
  if (Platform.isLinux || Platform.isWindows) {
    return min(8, max(1, Platform.numberOfProcessors));
  }
  return 2;
}

int? _appleCores() => using((arena) {
  final sysctl = DynamicLibrary.process()
      .lookupFunction<
        Int Function(
          Pointer<Utf8>,
          Pointer<Int32>,
          Pointer<Size>,
          Pointer<Void>,
          Size,
        ),
        int Function(
          Pointer<Utf8>,
          Pointer<Int32>,
          Pointer<Size>,
          Pointer<Void>,
          int,
        )
      >('sysctlbyname');
  final value = arena<Int32>();
  final size = arena<Size>()..value = sizeOf<Int32>();
  final name = 'hw.perflevel0.physicalcpu'.toNativeUtf8(allocator: arena);
  final failed = sysctl(name, value, size, nullptr, 0) != 0;
  return failed || value.value < 1 ? null : value.value;
});

/// The cores whose capacity is at least 90% of the largest one.
int? _androidBigCores() {
  final capacities = <int>[];
  try {
    for (var cpu = 0; ; cpu++) {
      final file = File('/sys/devices/system/cpu/cpu$cpu/cpu_capacity');
      if (!file.existsSync()) break;
      capacities.add(int.tryParse(file.readAsStringSync().trim()) ?? 0);
    }
  } on FileSystemException {
    return null;
  }
  final largest = capacities.fold(0, max);
  if (largest == 0) return null;
  return capacities.where((c) => c * 10 >= largest * 9).length;
}
