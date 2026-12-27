import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:tinyasr_for_dart/tinyasr_for_dart.dart';

void _setText(String text) {
  final doc = globalContext['document'] as JSObject;
  (doc['body'] as JSObject)['textContent'] = text.toJS;
}

Future<Uint8List> _get(String url) async {
  final promise = globalContext.callMethod<JSPromise<JSObject>>(
    'fetch'.toJS,
    url.toJS,
  );
  final response = await promise.toDart;
  final buffer = await response
      .callMethod<JSPromise<JSArrayBuffer>>('arrayBuffer'.toJS)
      .toDart;
  return buffer.toDart.asUint8List();
}

void _check(bool ok, String message) {
  if (!ok) throw StateError(message);
}

String _clean(String text) => text
    .toLowerCase()
    .replaceAll(RegExp(r'[^a-z\s]'), '')
    .replaceAll(RegExp(r'\s+'), ' ');

void main() {
  _setText('RUNNING');
  _run().then(
    (summary) => _setText('PASS: $summary'),
    onError: (Object e, StackTrace s) {
      _setText('FAIL: $e\n$s');
    },
  );
}

Future<String> _run() async {
  final cfg = globalContext['__smokeCfg'] as JSObject;
  final wavBytes = await _get('/jfk.wav');
  final audio = decodeWav(wavBytes);
  _check(audio.length > 16000 * 10, 'decoded wav length ${audio.length}');

  final store = ModelStore('web-models', baseUrl: Uri.parse('/mirror/'));
  final entry = ModelFile(
    name: 'web-copy.tzf',
    kind: ModelKind.speech,
    languages: const ['en', 'ru', 'uk'],
    downloadBytes: (cfg['gzLen'] as JSNumber).toDartInt,
    sha256: (cfg['gzSha'] as JSString).toDart,
  );
  final progress = <int>[];
  final installed = await store.download(
    entry,
    onProgress: (received, total) => progress.add(received),
  );
  _check(
    progress.isNotEmpty && progress.last == entry.downloadBytes,
    'progress',
  );
  _check(
    installed.languages.contains('en'),
    'model languages ${installed.languages}',
  );
  _check(store.installed('web-copy.tzf') != null, 'installed lookup');
  _check(store.list().length == 1, 'store list');
  final store2 = ModelStore('web-models', baseUrl: Uri.parse('/mirror/'));
  await store2.ready;
  _check(store2.installed('web-copy.tzf') != null, 'Cache Storage persistence');
  final badEntry = ModelFile(
    name: 'bad.tzf',
    kind: ModelKind.speech,
    languages: const [],
    downloadBytes: entry.downloadBytes,
    sha256: '0' * 64,
  );
  var badRejected = false;
  try {
    await store.download(badEntry);
  } on TinyAsrException {
    badRejected = true;
  }
  _check(badRejected, 'bad sha256 not rejected');
  final vadImported = await store.import('/models/silero_vad.onnx');
  _check(vadImported.kind == ModelKind.vad, 'import kind ${vadImported.kind}');

  final asr = await TinyAsr.load(
    modelPath: installed.path,
    vadPath: vadImported.path,
  );
  _check(TinyAsr.engineVersion == 10, 'engine version');
  _check(asr.languages.contains('en'), 'asr languages');

  final transProgress = <double>[];
  final words = await asr.transcribe(
    audio,
    language: 'en',
    onProgress: (p, _) => transProgress.add(p),
  );
  _check(transProgress.last == 1, 'transcribe progress $transProgress');
  _check(
    _clean(words.text).contains('ask not what your country can do for you'),
    'transcribe text: ${words.text}',
  );

  final stream = await asr.startStream(language: 'en');
  final events = <SpeechEvent>[];
  final done = Completer<void>();
  final sub = stream.events.listen(
    events.add,
    onDone: done.complete,
    onError: done.completeError,
  );
  for (var i = 0; i < audio.length; i += 1600) {
    stream.add(
      Float32List.sublistView(audio, i, minInt(i + 1600, audio.length)),
    );
  }
  await stream.finish();
  await done.future.timeout(const Duration(seconds: 10));
  await sub.cancel();
  final committed = <Word>[];
  var partials = 0;
  for (final e in events) {
    if (e is WordsCommitted) committed.addAll(e.words);
    if (e is WordsPartial) partials++;
  }
  _check(partials > 0, 'no partial events');
  _check(
    _clean(committed.text).contains('ask not what your country can do for you'),
    'stream committed text: ${committed.text}',
  );
  await asr.dispose();
  await asr.dispose();
  var disposedRejected = false;
  try {
    await asr.transcribe(audio, language: 'en');
  } on TinyAsrException {
    disposedRejected = true;
  }
  _check(disposedRejected, 'use after dispose not rejected');

  final detector = await LanguageDetector.load(
    modelPath: '/models/tinylid.bin',
    vadPath: '/models/silero_vad.onnx',
  );
  final found = await detector.detect(audio);
  _check(found?.code == 'en' && found!.probability > 0.5, 'detect $found');
  _check(
    await detector.detect(Float32List(16000 * 5)) == null,
    'silence detect',
  );
  await detector.dispose();

  await store.delete('web-copy.tzf');
  _check(store.installed('web-copy.tzf') == null, 'store delete');
  return 'js/wasm worker transcribe, stream, detect, store download/import/cache OK';
}

int minInt(int a, int b) => a < b ? a : b;
