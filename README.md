# tinyasr_for_dart

English | [简体中文](README.zh.md)

On-device speech recognition for Dart and Flutter, built on
[tinyasr](https://github.com/dkaraush/tinyasr) by dkaraush. Download an official
model or import your own file, then transcribe recordings or a live stream.
Audio is not sent anywhere. This is an unofficial community package.

**License: GPL-3.0-or-later.** tinyasr and its models are GPL, so an app that
ships this package is subject to the GPL. See [License](#license).

## Platforms

| Platform | Minimum | Architectures |
|---|---|---|
| Android | API 24 | arm64-v8a, armeabi-v7a (NEON), x86_64 |
| iOS | 13.0 | arm64 device; arm64 and x64 simulator |
| macOS | 11.0 | arm64, x64 |
| Linux | Ubuntu 22.04+ (glibc 2.34+) | x64, arm64 |
| Windows | Windows 10+ | x64, arm64 |
| Web | Browsers with WebAssembly SIMD | single-thread WASM |

Needs Dart 3.10+ (Flutter 3.38+). Native platforms use FFI and prebuilt dynamic
libraries; Web runs upstream WebAssembly in a dedicated Web Worker. The bundled
`example/` app targets Android, iOS and macOS.

As a data point, 11 s of audio took about 0.1–0.14 s on an Apple silicon Mac.

## Install

```sh
flutter pub add tinyasr_for_dart   # or: dart pub add tinyasr_for_dart
```

The first build downloads the native library for your target from this
repository's GitHub release and checks its sha256, so it needs access to
`github.com`.

To use libraries you built yourself (`native/build.sh <target>` in a checkout of
this repository), add this to your app's `pubspec.yaml`:

```yaml
hooks:
  user_defines:
    tinyasr_for_dart:
      local_build_dir: path/to/build/out
```

## Quick start

Every recognition needs a speech model and the VAD (voice activity detection)
model.

```dart
import 'dart:io';

import 'package:tinyasr_for_dart/tinyasr_for_dart.dart';

Future<void> main() async {
  // In a Flutter app use a directory from path_provider, for example
  // getApplicationSupportDirectory().
  final store = ModelStore(Directory('models'));

  // About 35 MB in total. Returns at once when already installed.
  final model = await store.download(
    ModelCatalog.speech.firstWhere((m) => m.name == 'en-ru-uk.tzf'),
    onProgress: (received, total) => print('$received / $total'),
  );
  final vad = await store.download(ModelCatalog.vad);

  final asr = await TinyAsr.load(modelPath: model.path, vadPath: vad.path);
  final samples = decodeWav(await File('speech.wav').readAsBytes());
  final words = await asr.transcribe(samples, language: 'en');
  print(words.text);
  await asr.dispose();
}
```

Each `Word` has `start` and `end` times. `transcribe` also takes `onProgress`, a
`CancelToken` and a `SpeechContext` (names and terms to favor). `download` takes
a `CancelToken` too; an interrupted download resumes on the next call.

The snippets below continue from this one (`store`, `vad`, `asr`, `samples`).

## Import your own model file

```dart
final imported = await store.import('/path/to/model.tzf.gz');
print('${imported.kind} ${imported.languages}');
```

The file may be gzipped or not. Its kind (speech, VAD, paragraphs, language
identification) is read from the contents, and the languages of a speech model
from its header. Speech models in the old TZF1 and TZF2 formats are rejected.
`store.list()` and `store.delete(name)` manage what is installed.

## Live recognition

```dart
final stream = await asr.startStream(language: 'en');
var finalWords = <Word>[];
final done = stream.events.forEach((event) {
  switch (event) {
    case WordsCommitted():
      finalWords.addAll(event.words);
    case WordsReplaced():
      finalWords = [...event.words];
    case WordsPartial():
      print('${finalWords.text} … ${event.words.text}');
    case SpeechPause():
      break;
  }
});

// Call add() with each block from the microphone. For 16-bit PCM bytes, use
// stream.add(pcm16ToFloat(bytes)).
stream.add(samples);
await stream.finish();
await done;
print(finalWords.text);
```

This package does not record audio; use a recorder package that delivers 16 kHz
mono PCM16.

## Language detection

Recognition takes one language. To find out which one is spoken:

```dart
final lid = await store.download(ModelCatalog.languageId);
final detector = await LanguageDetector.load(
  modelPath: lid.path,
  vadPath: vad.path,
);
// null when there is no speech. `candidates` narrows the choice.
final found = await detector.detect(samples, candidates: ['en', 'ru', 'uk']);
print('${found?.code} ${found?.probability}');
await detector.dispose();
```

The codes are those in `detector.languages`. They are not always the codes of a
speech model (the Chinese model takes `zh-Hans` and `zh-Hant`).

## Paragraphs

With the paragraph model loaded, the words include `"\n"` and `"\n\n"`, which
`words.text` keeps.

```dart
final paragraphs = await store.download(ModelCatalog.paragraphs);
final withBreaks = await TinyAsr.load(
  modelPath: model.path,
  vadPath: vad.path,
  paragraphModelPath: paragraphs.path,
);
```

In a live stream the breaks arrive at the end as one `WordsReplaced` event, and
only for longer texts (at least 300 characters and 2 committed pieces).

## Model mirror

```dart
final store = ModelStore(
  Directory('models'),
  baseUrl: Uri.parse('https://example.com/tinyasr/'),
);
```

The mirror serves the `<name>.gz` files. Downloads are checked against the
official sha256 whatever the address. This does not change where the build
downloads the native library from.

## Web

On Web there is no `dart:ffi` and no filesystem. Inference runs single-threaded
in a dedicated Web Worker from `.wasm` modules bundled with the package (so the
first build does not need to download them separately on Web), with relaxed SIMD
and plain SIMD128 fallbacks.

Paths passed to `TinyAsr.load` and `LanguageDetector.load` are fetchable URLs
(relative asset paths, `https:` URLs or `blob:` URLs) or the virtual paths
returned by the Web `ModelStore`. `ModelStore` on Web takes a namespace string
instead of a `Directory`; it downloads with `fetch`, checks sha256, gunzips with
`DecompressionStream` and persists unpacked models in Cache Storage:

```dart
// Web only (e.g. behind kIsWeb in a Flutter app):
final store = ModelStore('models');
final model = await store.download(
  ModelCatalog.speech.firstWhere((m) => m.name == 'en-ru-uk.tzf'),
);
final vad = await store.download(ModelCatalog.vad);
final asr = await TinyAsr.load(modelPath: model.path, vadPath: vad.path);
// samples is a 16 kHz mono Float32List from decodeWav or pcm16ToFloat.
print((await asr.transcribe(samples, language: 'en')).text);
await asr.dispose();
```

- Cross-origin model URLs and mirrors must send CORS headers
  (`Access-Control-Allow-Origin`, and `Content-Range` exposed for resume).
- Persisted Cache Storage models are loaded asynchronously; `await store.ready`
  before relying on `store.list()` or `store.installed()` right after page load.
- Web inference is single-threaded per `TinyAsr`/`LanguageDetector`; each
  instance runs in its own Web Worker and `dispose()` terminates it, reclaiming
  all WebAssembly memory. `ModelStore.import` on Web accepts a URL or `blob:`
  object URL (for `<input type=file>`, pass `URL.createObjectURL(file)`).

## App permissions

| Platform | Needed for downloading models | Needed for the microphone |
|---|---|---|
| Android (`AndroidManifest.xml`) | `android.permission.INTERNET` | `android.permission.RECORD_AUDIO` |
| iOS (`Info.plist`) | — | `NSMicrophoneUsageDescription` |
| macOS (both `.entitlements` files) | `com.apple.security.network.client` | `com.apple.security.device.audio-input`, plus `NSMicrophoneUsageDescription` in `Info.plist` |

A sandboxed macOS app that lets the user pick model or audio files also needs
`com.apple.security.files.user-selected.read-only`.

## Models

The official models come from
[TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR)
(GPL-3.0), pinned to one revision in `ModelCatalog`. Speech models are about
30–40 MB to download; VAD 2 MB, paragraphs 0.7 MB, language identification
4 MB.

A speech model is named after its languages:

`am`, `ar`, `be`, `bg-sr-hr-bs-sl-mk`, `bn`, `el`, `en-es-it-pt`, `en-km`,
`en-ru-uk`, `fa`, `fr-de`, `gu-bn-pa-si-or-as`, `he`, `hi-mr-ur`, `hu-fi-et`,
`id-ms`, `ja`, `ka-hy`, `kk-ky`, `ko`, `ku`, `lt-lv`, `mn`, `my`,
`nl-sv-no-da-is-af`, `pl-cs-sk`, `ro-sq`, `ta-te-kn-ml`, `tg`, `th-lo`, `tk`,
`tr-az`, `tt-ba`, `uz` (also `en`), `vi`, `yue`, `zh`

`ModelCatalog.forLanguage('en')` lists the models for a code, and
`ModelFile.languages` gives the exact codes, including variants such as `ar-EG`
or `zh-Hans`.

## Limits

- One language per recognition.
- Audio is 16 kHz mono. `decodeWav` converts WAV files; mp3, m4a and other
  compressed formats are not decoded.
- No audio recording.
- `decodeWav` is synchronous CPU work; run large or non-16 kHz WAV decoding in an
  isolate (`compute`/`Isolate.run`) on native platforms, or a Worker on Web.
- `LanguageDetector.detect` reads the first 60 seconds of audio. Always call
  `dispose()` on models and detectors; Web also releases its worker on dispose.

## License

[GPL-3.0-or-later](LICENSE), like tinyasr and its models. An app that ships this
package is subject to the GPL. Third-party components are listed in
[THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).
