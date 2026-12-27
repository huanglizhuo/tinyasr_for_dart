import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:tinyasr_for_dart/src/engine.dart';
import 'package:tinyasr_for_dart/src/engine_worker.dart';
import 'package:tinyasr_for_dart/src/types.dart';

const _model = '.cache/models/en-ru-uk.tzf';
const _vad = '.cache/models/silero_vad.onnx';
const _para = '.cache/models/tinypar.tpar';
const _lid = '.cache/models/tinylid.bin';
const _quote = 'ask not what your country can do for you';

/// jfk.wav is 16 kHz mono PCM16.
Float32List _jfk() {
  final bytes = File('test/fixtures/jfk.wav').readAsBytesSync();
  final data = ByteData.sublistView(bytes);
  var at = 12;
  while (String.fromCharCodes(bytes, at, at + 4) != 'data') {
    final size = data.getUint32(at + 4, Endian.little);
    at += 8 + size + (size & 1);
  }
  final count = min(
    data.getUint32(at + 4, Endian.little),
    bytes.length - at - 8,
  );
  return Float32List.fromList([
    for (var i = 0; i < count ~/ 2; i++)
      data.getInt16(at + 8 + 2 * i, Endian.little) / 32768,
  ]);
}

String _plain(Iterable<Word> words) => words.text
    .toLowerCase()
    .replaceAll(RegExp(r'[^a-z\s]'), '')
    .replaceAll(RegExp(r'\s+'), ' ');

/// Feeds [audio] in [step]s and returns every event up to the close.
Future<List<SpeechEvent>> _live(
  TinyAsr asr,
  Float32List audio, {
  int step = 1600,
}) async {
  final stream = await asr.startStream(language: 'en');
  final events = stream.events.toList();
  for (var i = 0; i < audio.length; i += step) {
    stream.add(Float32List.sublistView(audio, i, min(i + step, audio.length)));
    await Future<void>.delayed(Duration.zero);
  }
  await stream.finish();
  return events;
}

/// The final words: commits, unless a replace supersedes them.
List<Word> _finalWords(List<SpeechEvent> events) {
  final words = <Word>[];
  for (final event in events) {
    if (event is WordsCommitted) words.addAll(event.words);
    if (event is WordsReplaced) {
      words
        ..clear()
        ..addAll(event.words);
    }
  }
  return words;
}

Matcher get _asrError => throwsA(isA<TinyAsrException>());

class _Nothing implements WorkerState {
  @override
  void dispose() {}
}

int Function(_Nothing) _one() =>
    (_) => 1;
int Function(_Nothing) _die() =>
    (_) => Isolate.exit();

List<SpeechEvent> Function(SpeechState) _pushMissingSession() =>
    (s) => s.pushSession(999, Float32List(0));

List<SpeechEvent> Function(SpeechState) _finishMissingSession() =>
    (s) => s.finishSession(999);

(List<Word>, double) Function(SpeechState) _pushMissingFile() =>
    (s) => s.pushFile(999, Float32List(0), false);

void main() {
  final jfk = _jfk();
  final long = Float32List(jfk.length * 3)
    ..setAll(0, jfk)
    ..setAll(jfk.length, jfk)
    ..setAll(jfk.length * 2, jfk);
  Future<TinyAsr> load({String? para}) =>
      TinyAsr.load(modelPath: _model, vadPath: _vad, paragraphModelPath: para);

  group('TinyAsr', () {
    late TinyAsr asr;
    setUpAll(() async => asr = await load());
    tearDownAll(() => asr.dispose());

    test('transcribes a recording', () async {
      expect(TinyAsr.engineVersion, 10);
      expect(asr.languages, containsAll(['en', 'ru', 'uk']));
      final clock = Stopwatch()..start();
      final words = await asr.transcribe(jfk, language: 'en');
      final seconds = clock.elapsedMicroseconds / 1e6;
      final audio = jfk.length / 16000;
      print(
        'jfk.wav: ${audio.toStringAsFixed(2)} s of audio in '
        '${seconds.toStringAsFixed(3)} s '
        '(${(audio / seconds).toStringAsFixed(1)}x real time)\n${words.text}',
      );
      expect(_plain(words), contains(_quote));
      var previous = Duration.zero;
      for (final word in words) {
        expect(word.start, greaterThanOrEqualTo(previous));
        expect(word.end, greaterThanOrEqualTo(word.start));
        previous = word.start;
      }
      expect(previous.inSeconds, inInclusiveRange(8, 11));
    });

    test('reports progress and the new words', () async {
      final progress = <double>[];
      final found = <Word>[];
      final words = await asr.transcribe(
        long,
        language: 'en',
        beam: 1,
        context: const SpeechContext(title: 'John Kennedy'),
        onProgress: (p, w) {
          progress.add(p);
          found.addAll(w);
        },
      );
      expect(progress.length, 4);
      expect(progress, orderedEquals([...progress]..sort()));
      expect(progress.first, greaterThanOrEqualTo(0));
      expect(progress.last, 1);
      expect(found.text, words.text);
      expect(words.last.start.inSeconds, greaterThan(28));
      expect(await asr.transcribe(Float32List(0), language: 'en'), isEmpty);
    });

    test('works after a cancelled or failed transcription', () async {
      final cancel = CancelToken();
      var calls = 0;
      await expectLater(
        asr.transcribe(
          long,
          language: 'en',
          cancel: cancel,
          onProgress: (_, _) {
            calls++;
            cancel.cancel();
          },
        ),
        throwsA(isA<CancelledException>()),
      );
      expect(calls, 1);
      await expectLater(
        asr.transcribe(
          jfk,
          language: 'en',
          onProgress: (_, _) => throw const FormatException('callback'),
        ),
        throwsFormatException,
      );
      expect(
        _plain(await asr.transcribe(jfk, language: 'en')),
        contains(_quote),
      );
    });

    test('rejects a wrong language and bad arguments', () async {
      for (final language in ['xx', '', 'en,ru']) {
        await expectLater(asr.transcribe(jfk, language: language), _asrError);
        await expectLater(asr.startStream(language: language), _asrError);
      }
      await expectLater(
        asr.transcribe(jfk, language: 'en', beam: -1),
        throwsRangeError,
      );
    });

    test('recognizes a live stream', () async {
      final stream = await asr.startStream(language: 'en');
      for (var i = 0; i < jfk.length; i += 1600) {
        stream.add(Float32List.sublistView(jfk, i, min(i + 1600, jfk.length)));
      }
      final finished = stream.finish();
      expect(() => stream.add(jfk), throwsStateError);
      // Listening late: the events were buffered.
      await finished;
      final events = await stream.events.toList();
      expect(events.whereType<WordsPartial>(), isNotEmpty);
      expect(events.whereType<WordsCommitted>(), isNotEmpty);
      expect(events.whereType<SpeechPause>(), isNotEmpty);
      expect(_plain(_finalWords(events)), contains(_quote));
      await stream.finish();
      await stream.cancel();
    });

    test('cancels a live stream', () async {
      final stream = await asr.startStream(language: 'en', lowCpu: true);
      final events = stream.events.toList();
      stream.add(jfk);
      await stream.cancel();
      await events;
      expect(() => stream.add(jfk), throwsStateError);
      await stream.finish();
    });

    test('cancels a large burst of audio promptly', () async {
      // Baseline single chunk on this machine so slow CPUs/CI don't flake.
      final warm = await asr.startStream(language: 'en');
      warm.events.listen((_) {});
      warm.add(jfk);
      final warmSw = Stopwatch()..start();
      await warm.cancel();
      final chunkSeconds = warmSw.elapsedMicroseconds / 1e6;

      final stream = await asr.startStream(language: 'en');
      final events = stream.events.toList();
      for (var i = 0; i < 100; i++) {
        stream.add(jfk);
      }
      final clock = Stopwatch()..start();
      await stream.cancel();
      final seconds = clock.elapsedMicroseconds / 1e6;
      print('burst cancel of 100 chunks: ${seconds.toStringAsFixed(3)} s');
      expect(seconds, lessThan(max(10, chunkSeconds * 6)));
      await events;
      expect(() => stream.add(jfk), throwsStateError);
      await stream.finish();
      await stream.cancel();
    });

    test(
      'cancel during pending finish still closes and frees promptly',
      () async {
        final warm = await asr.startStream(language: 'en');
        warm.events.listen((_) {});
        warm.add(jfk);
        final warmSw = Stopwatch()..start();
        await warm.cancel();
        final chunkSeconds = warmSw.elapsedMicroseconds / 1e6;

        final stream = await asr.startStream(language: 'en');
        final events = stream.events.toList();
        for (var i = 0; i < 50; i++) {
          stream.add(jfk);
        }
        final clock = Stopwatch()..start();
        final finishing = stream.finish();
        final cancelling = stream.cancel();
        await Future.wait([finishing, cancelling, events]);
        final seconds = clock.elapsedMicroseconds / 1e6;
        print(
          'cancel during finish of 50 chunks: ${seconds.toStringAsFixed(3)} s',
        );
        expect(seconds, lessThan(max(10, chunkSeconds * 6)));
        expect(() => stream.add(jfk), throwsStateError);
        await stream.finish();
        await stream.cancel();
      },
    );

    test('runs two streams next to transcriptions', () async {
      final order = <int>[];
      final results = await Future.wait([
        _live(asr, jfk).then(_finalWords),
        _live(asr, jfk, step: 4000).then(_finalWords),
        asr.transcribe(long, language: 'en').whenComplete(() => order.add(1)),
        asr.transcribe(jfk, language: 'en').whenComplete(() => order.add(2)),
      ]);
      for (final words in results) {
        expect(_plain(words), contains(_quote));
      }
      expect(order, [1, 2]);
    });
  });

  test('uses the paragraph model', () async {
    final asr = await load(para: _para);
    addTearDown(asr.dispose);
    expect(_plain(await asr.transcribe(jfk, language: 'en')), contains(_quote));
    // The library replaces the words only when there is enough text.
    final events = await _live(asr, long);
    expect(events.whereType<WordsReplaced>(), hasLength(1));
    expect(_plain(_finalWords(events)), contains(_quote));
  });

  test('dispose ends pending work and may be repeated', () async {
    final asr = await load();
    final stream = await asr.startStream(language: 'en');
    final events = expectLater(
      stream.events,
      emitsThrough(emitsError(isA<TinyAsrException>())),
    );
    stream.add(jfk);
    final transcribing = expectLater(
      asr.transcribe(long, language: 'en'),
      _asrError,
    );
    final waiting = expectLater(asr.transcribe(jfk, language: 'en'), _asrError);
    final starting = expectLater(asr.startStream(language: 'en'), _asrError);
    final finishing = expectLater(stream.finish(), _asrError);
    final first = asr.dispose();
    await Future.wait([first, asr.dispose()]);
    await Future.wait([events, transcribing, waiting, starting, finishing]);
    expect(() => stream.add(jfk), _asrError);
    await expectLater(stream.finish(), _asrError);
    await stream.cancel();
    await expectLater(asr.transcribe(jfk, language: 'en'), _asrError);
    await expectLater(asr.startStream(language: 'en'), _asrError);
    await asr.dispose();
  });

  test('a dead isolate ends every wait', () async {
    final worker = await Worker.spawn(_Nothing.new);
    var died = false;
    worker.onDeath = () => died = true;
    expect(await worker.call(_one()), 1);
    final dying = expectLater(worker.call(_die()), _asrError);
    final queued = expectLater(worker.call(_one()), _asrError);
    await Future.wait([dying, queued]);
    expect(died, isTrue);
    await expectLater(worker.call(_one()), _asrError);
    await worker.close();
  });

  test('rejects missing and damaged files', () async {
    final dir = Directory.systemTemp.createTempSync('engine_test');
    addTearDown(() => dir.deleteSync(recursive: true));
    final junk = '${dir.path}/junk';
    File(junk).writeAsBytesSync(List.generate(4096, (i) => i % 251));
    for (final bad in ['${dir.path}/missing', junk]) {
      await expectLater(TinyAsr.load(modelPath: bad, vadPath: _vad), _asrError);
      await expectLater(
        TinyAsr.load(modelPath: _model, vadPath: bad),
        _asrError,
      );
      await expectLater(load(para: bad), _asrError);
      await expectLater(
        LanguageDetector.load(modelPath: bad, vadPath: _vad),
        _asrError,
      );
      await expectLater(
        LanguageDetector.load(modelPath: _lid, vadPath: bad),
        _asrError,
      );
    }
  });

  test('detects the language', () async {
    final detector = await LanguageDetector.load(
      modelPath: _lid,
      vadPath: _vad,
    );
    addTearDown(detector.dispose);
    expect(detector.languages, containsAll(['en', 'ru', 'uk']));
    final found = await detector.detect(jfk);
    expect(found?.code, 'en');
    expect(found!.probability, greaterThan(0.5));
    expect((await detector.detect(jfk, candidates: ['ru', 'en']))?.code, 'en');
    expect(await detector.detect(Float32List(16000 * 5)), isNull);
    expect(await detector.detect(Float32List(0)), isNull);
    await expectLater(
      detector.detect(jfk, candidates: []),
      throwsArgumentError,
    );
    final pending = detector.detect(jfk);
    await Future.wait([detector.dispose(), detector.dispose()]);
    expect((await pending)?.code, 'en');
    await expectLater(detector.detect(jfk), _asrError);
  });

  test('bounds language detection to the first minute', () async {
    final detector = await LanguageDetector.load(
      modelPath: _lid,
      vadPath: _vad,
      threads: 2,
    );
    addTearDown(detector.dispose);
    const minute = 60 * 16000;
    final longAudio = Float32List(300 * 16000)..setAll(0, jfk);
    final firstMinute = await detector.detect(
      Float32List.sublistView(longAudio, 0, minute),
    );
    final clock = Stopwatch()..start();
    final found = await detector.detect(longAudio);
    final seconds = clock.elapsedMicroseconds / 1e6;
    print('300 s language detect: ${seconds.toStringAsFixed(3)} s');
    expect(seconds, lessThan(3));
    expect(found?.code, 'en');
    expect(found?.code, firstMinute?.code);

    final lateInWindow = Float32List(300 * 16000)..setAll(40 * 16000, jfk);
    expect((await detector.detect(lateInWindow))?.code, 'en');
    final afterWindow = Float32List(300 * 16000)..setAll(70 * 16000, jfk);
    expect(await detector.detect(afterWindow), isNull);
  });

  test('rejects non-positive thread counts before spawning workers', () async {
    await expectLater(
      TinyAsr.load(modelPath: _model, vadPath: _vad, threads: 0),
      throwsArgumentError,
    );
    await expectLater(
      TinyAsr.load(modelPath: _model, vadPath: _vad, threads: -2),
      throwsArgumentError,
    );
    await expectLater(
      LanguageDetector.load(modelPath: _lid, vadPath: _vad, threads: 0),
      throwsArgumentError,
    );
  });

  test('worker rejects unknown file and session ids cleanly', () async {
    final worker = await Worker.spawn(SpeechState.new);
    addTearDown(worker.close);
    final unknown = throwsA(
      isA<TinyAsrException>().having(
        (e) => e.message,
        'message',
        'Unknown or closed file/session',
      ),
    );
    await expectLater(worker.call(_pushMissingSession()), unknown);
    await expectLater(worker.call(_finishMissingSession()), unknown);
    await expectLater(worker.call(_pushMissingFile()), unknown);
  });
}
