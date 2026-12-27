# tinyasr_for_dart

[English](README.md) | 简体中文

用于 Dart 和 Flutter 的端侧语音识别，基于 dkaraush 的
[tinyasr](https://github.com/dkaraush/tinyasr)。可以下载官方模型或导入自己的模型文件，然后识别录音或实时音频流。音频不会发送到任何地方。本包是非官方的社区项目。

**许可证：GPL-3.0-or-later。** tinyasr 及其模型采用 GPL，因此随应用分发本包时，该应用受 GPL 约束。见[许可证](#许可证)。

## 平台

| 平台 | 最低版本 | 架构 |
|---|---|---|
| Android | API 24 | arm64-v8a、armeabi-v7a（需 NEON）、x86_64 |
| iOS | 13.0 | 真机 arm64；模拟器 arm64 和 x64 |
| macOS | 11.0 | arm64、x64 |
| Linux | Ubuntu 22.04+（glibc 2.34+） | x64、arm64 |
| Windows | Windows 10+ | x64、arm64 |
| Web | 支持 WebAssembly SIMD 的浏览器 | 单线程 WASM |

需要 Dart 3.10+（Flutter 3.38+）。原生平台通过 FFI 加载预编译动态库；Web 在专用 Web Worker 中运行上游 WebAssembly。随附的 `example/` 示例应用仍以 Android、iOS 和 macOS 为目标平台。

实测参考：在 Apple 芯片的 Mac 上，11 秒音频约用时 0.1–0.14 秒。

## 安装

```sh
flutter pub add tinyasr_for_dart   # or: dart pub add tinyasr_for_dart
```

首次构建时会从本仓库的 GitHub release 下载目标平台的原生库并校验 sha256，因此需要能访问 `github.com`。

如果要使用自己编译的库（在本仓库的检出目录中运行 `native/build.sh <target>`），在应用的 `pubspec.yaml` 中加入：

```yaml
hooks:
  user_defines:
    tinyasr_for_dart:
      local_build_dir: path/to/build/out
```

## 快速开始

每次识别都需要一个语音模型和 VAD（语音活动检测）模型。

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

每个 `Word` 带有 `start` 和 `end` 时间。`transcribe` 还支持 `onProgress`、`CancelToken` 和 `SpeechContext`（希望优先识别的人名、术语）。`download` 也支持 `CancelToken`；中断的下载在下次调用时续传。

下面的代码片段接着上例（沿用 `store`、`vad`、`asr`、`samples`）。

## 导入自己的模型文件

```dart
final imported = await store.import('/path/to/model.tzf.gz');
print('${imported.kind} ${imported.languages}');
```

文件可以是 gzip 压缩的，也可以不是。模型类型（语音、VAD、分段、语种识别）根据文件内容判断，语音模型的语言从文件头读取。旧的 TZF1、TZF2 格式语音模型会被拒绝。用 `store.list()` 和 `store.delete(name)` 管理已安装的模型。

## 实时识别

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

本包不负责录音；请使用能提供 16 kHz 单声道 PCM16 的录音包。

## 语种识别

一次识别只用一种语言。要判断说的是哪种语言：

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

返回的代码来自 `detector.languages`，不一定与语音模型的代码一致（中文模型接受 `zh-Hans` 和 `zh-Hant`）。

## 分段

加载分段模型后，词中会包含 `"\n"` 和 `"\n\n"`，`words.text` 会保留它们。

```dart
final paragraphs = await store.download(ModelCatalog.paragraphs);
final withBreaks = await TinyAsr.load(
  modelPath: model.path,
  vadPath: vad.path,
  paragraphModelPath: paragraphs.path,
);
```

实时流中，分段结果在结束时通过一个 `WordsReplaced` 事件给出，且仅限较长的文本（至少 300 个字符、2 段已提交内容）。

## 模型镜像

```dart
final store = ModelStore(
  Directory('models'),
  baseUrl: Uri.parse('https://example.com/tinyasr/'),
);
```

镜像需要提供 `<name>.gz` 文件。无论地址是什么，下载内容都按官方 sha256 校验。此设置不影响构建时原生库的下载地址。

## Web

Web 上没有 `dart:ffi` 和文件系统，推理在专用 Web Worker 中运行单线程 WebAssembly，`.wasm` 模块随包内置（因此 Web 首次构建无需再单独下载它们），并优先使用 relaxed SIMD、回退到普通 SIMD128。

传给 `TinyAsr.load` 和 `LanguageDetector.load` 的路径可以是浏览器可 fetch 的 URL（相对资源路径、`https:` URL 或 `blob:` URL），也可以是 Web 版 `ModelStore` 返回的虚拟路径。Web 上 `ModelStore` 的参数是命名空间字符串而非 `Directory`：用 `fetch` 下载、校验 sha256、通过 `DecompressionStream` 解压，并将解压后的模型持久化到 Cache Storage：

```dart
// 仅在 Web 上使用（例如在 Flutter 中配合 kIsWeb 分支）：
final store = ModelStore('models');
final model = await store.download(
  ModelCatalog.speech.firstWhere((m) => m.name == 'en-ru-uk.tzf'),
);
final vad = await store.download(ModelCatalog.vad);
final asr = await TinyAsr.load(modelPath: model.path, vadPath: vad.path);
// samples 是由 decodeWav 或 pcm16ToFloat 得到的 16 kHz 单声道 Float32List。
```

- 跨源模型 URL 和镜像必须带 CORS 头（`Access-Control-Allow-Origin`，续传还需暴露 `Content-Range`）。
- 缓存在 Cache Storage 的模型异步恢复；页面刷新后若立即使用 `store.list()` / `store.installed()`，请先 `await store.ready`。
- Web 上每个 `TinyAsr` / `LanguageDetector` 都在独立的 Web Worker 中单线程运行；`dispose()` 会终止该 Worker 并回收全部 WASM 内存。Web 版 `ModelStore.import` 接受 URL 或 `blob:` 对象 URL（本地文件选择器可用 `URL.createObjectURL(file)`）。

## 应用权限

| 平台 | 下载模型需要 | 使用麦克风需要 |
|---|---|---|
| Android（`AndroidManifest.xml`） | `android.permission.INTERNET` | `android.permission.RECORD_AUDIO` |
| iOS（`Info.plist`） | — | `NSMicrophoneUsageDescription` |
| macOS（两个 `.entitlements` 文件） | `com.apple.security.network.client` | `com.apple.security.device.audio-input`，以及 `Info.plist` 中的 `NSMicrophoneUsageDescription` |

启用沙盒的 macOS 应用如果让用户选择模型或音频文件，还需要 `com.apple.security.files.user-selected.read-only`。

## 模型

官方模型来自 [TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR)（GPL-3.0），`ModelCatalog` 固定到其中一个版本。语音模型下载量约 30–40 MB；VAD 2 MB，分段 0.7 MB，语种识别 4 MB。

语音模型以其支持的语言命名：

`am`, `ar`, `be`, `bg-sr-hr-bs-sl-mk`, `bn`, `el`, `en-es-it-pt`, `en-km`,
`en-ru-uk`, `fa`, `fr-de`, `gu-bn-pa-si-or-as`, `he`, `hi-mr-ur`, `hu-fi-et`,
`id-ms`, `ja`, `ka-hy`, `kk-ky`, `ko`, `ku`, `lt-lv`, `mn`, `my`,
`nl-sv-no-da-is-af`, `pl-cs-sk`, `ro-sq`, `ta-te-kn-ml`, `tg`, `th-lo`, `tk`,
`tr-az`, `tt-ba`, `uz` （也含 `en`）, `vi`, `yue`, `zh`

`ModelCatalog.forLanguage('en')` 列出支持某个代码的模型，`ModelFile.languages` 给出确切的代码，包括 `ar-EG`、`zh-Hans` 等变体。

## 限制

- 一次识别只用一种语言。
- 音频为 16 kHz 单声道。`decodeWav` 可转换 WAV 文件；不解码 mp3、m4a 等压缩格式。
- 不支持录音。
- `decodeWav` 是同步 CPU 操作：原生平台大文件或非 16 kHz 重采样请在 isolate（`compute`/`Isolate.run`）中运行，Web 上建议在 Worker 中处理。
- `LanguageDetector.detect` 只读取前 60 秒音频。请对模型和语种识别器调用 `dispose()`；Web 的 `dispose()` 也会终止 Worker 释放 WASM 内存。

## 许可证

[GPL-3.0-or-later](LICENSE)，与 tinyasr 及其模型一致。随应用分发本包时，该应用受 GPL 约束。第三方组件见 [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES)。
