# tinyasr_for_dart 0.1.0 计划

目标：Dart/Flutter 包，封装 [tinyasr](https://github.com/dkaraush/tinyasr)，在 Android、iOS、macOS 上能下载官方模型、导入用户自有模型、识别语音；附 Flutter demo；发布到 GitHub 公开仓库 `huanglizhuo/tinyasr_for_dart` 和 pub.dev。

许可证 GPL-3.0-or-later（跟随上游，模型同样是 GPL）。0.1.0 不含 Web、Windows、Linux；0.2.0 已扩展支持 Linux、Windows 和 Web（见 README 与 CHANGELOG）。不含录音和 mp3/m4a 解码。

## 结构

| 部分 | 文件 | 状态 |
|---|---|---|
| 原生编译（8 个目标，固定上游提交） | `native/` | 完成 |
| 构建 hook（本地库优先，否则下载 release 并校验 sha256） | `hook/build.dart` | 完成，待 release 后验证下载路径 |
| FFI 绑定 | `lib/src/ffi/bindings.g.dart` | 生成完成 |
| 公开类型、模型目录 | `lib/src/types.dart`、`model_catalog*.dart` | 完成，锁定 |
| 引擎 | `lib/src/engine.dart` | 任务 A |
| 模型仓库、音频 | `lib/src/model_store.dart`、`audio.dart` | 任务 B |
| Flutter demo | `example/` | 任务 C |
| CI、发布、文档 | `.github/`、`tool/`、README 等 | 任务 D |

`lib/` 里已有的签名和文档注释就是接口约定。任务之间只通过它们配合，签名锁定；确实要改就停下来报告。

## 任务 A：引擎

只改 `lib/src/engine.dart`、`lib/src/engine_worker.dart`（需要时新建）、`test/engine_test.dart`。

- 每个 `TinyAsr` / `LanguageDetector` 一个长驻 isolate，它独占所有原生指针。协议是请求/应答，按顺序处理。
- `transcribe` 由主 isolate 驱动：一次发一段音频（约 10 s），worker 推入并取完 `tinyasr_file_next`，返回词和位置，主 isolate 再发下一段。取消、进度、与直播流交错都由此得到。进度用「已解码位置 / 总时长」，单调不减，结束时为 1。
- 直播流：每次 `add` 一个请求，应答里的事件送进 `events`。partial 是 `open` + `tail`。
- 语言在 Dart 侧不预判，以 C 库返回的 err 为准。
- 线程数默认值：Apple 读 `sysctlbyname("hw.perflevel0.physicalcpu")`；Android 数 `/sys/devices/system/cpu/cpu*/cpu_capacity` 不低于最大值 90% 的核；读不到用 2。不做绑核（isolate 会换线程）。
- 出错路径不能泄漏：加载失败要释放模型并结束 isolate；worker 意外退出时所有等待中的 Future 以 `TinyAsrException` 结束，不能永久挂起；`dispose` 释放顺序是 session/file → models。

验收：`dart test test/engine_test.dart` 用真实模型（`.cache/models`）和 `test/fixtures/jfk.wav` 通过。覆盖：整段识别（文本含 "ask not what your country can do for you"，时间单调）、进度、取消后引擎仍可用、流式识别（partial、commit、结束后关闭）、两个流加一个 transcribe 同时跑、段落模型、语种识别（en）与静音返回 null、错误语言/损坏文件/缺失文件抛 `TinyAsrException`、dispose 时有未完成任务不挂起、dispose 两次。

## 任务 B：模型仓库与音频

只改 `lib/src/model_store.dart`、`lib/src/audio.dart`、`test/model_store_test.dart`、`test/audio_test.dart`。

- 下载：`baseUrl` + `<name>.gz` → `<name>.gz.part`（`Range` 续传；服务器回 200 就从头来，416 就删掉重来）→ 校验整个压缩文件的 sha256 → 流式解压到临时文件 → 原子改名为 `<name>`。校验失败要删除 `.part` 并抛 `TinyAsrException`。同一个 store 对同一模型并发调用 `download` 只下载一次。`HttpClient` 用 `findProxyFromEnvironment`，有连接超时和读取停滞超时。
- `cancel` 要在数据块之间生效，保留 `.part`。
- 导入：gzip 按文件头识别。类型按内容识别：`TZF1`–`TZF7`、`TPAR4\0\0\0`、`TLID`、ONNX（protobuf 开头，producer 为 `silero`：字节 `08 xx 12 06 "silero"`）。语音模型保留原文件名（去掉 `.gz`，非 `.tzf` 结尾补上），其余存成目录里的标准名。流式处理，不把整个文件读进内存。失败不留临时文件，不破坏已有的同名模型。
- 语言从 TZF 文件头读：magic(4) | u32 个数 × {str 键, i32 值} | TZF3 起：u32 个数 × {str 键, str 值}；str 是 u16 长度 + UTF-8，小端。个数取 `n_langs`，名字取 `lang.<i>`。TZF1/2 没有语言名：抛 `TinyAsrException`。长度要防恶意值。
- 传给 `installed` / `delete` 的名字不能跳出目录。
- 音频：WAV 按 chunk 解析，支持 WAVE_FORMAT_EXTENSIBLE、`data` 长度为 0 或 0xFFFFFFFF（取到文件尾）、奇数长度补齐；多声道取平均；重采样用加窗 sinc 低通，不能混叠。

验收：测试用本地 `HttpServer`，不访问外网。覆盖：下载、续传、不支持 Range、中途断线、取消后续传、校验失败、并发、镜像、导入 gz 和非 gz、垃圾文件、截断的 gz、路径跳出、列表、删除。音频覆盖各位深、立体声、48k→16k 保留 1 kHz 且压制 10 kHz、坏文件。

## 任务 C：Flutter demo

只改 `example/`。平台 android、ios、macos。

- 一个页面流程就够：选语言 → 下载（进度、取消、续传）或导入本地文件 → 识别。识别有三种入口：内置示例音频、选 WAV 文件、麦克风直播（`record`，PCM16 16 kHz 单声道流）。
- 展示：已装模型与删除、识别文本（最终词与临时词区分）、耗时与实时率、错误信息。可选开关：段落模型、自动识别语种。
- 镜像地址可在界面里改。
- 权限：Android `INTERNET`、`RECORD_AUDIO`；iOS/macOS `NSMicrophoneUsageDescription`；macOS entitlement：sandbox、network.client、audio-input、files.user-selected.read-only（debug 与 release 都要）。
- `integration_test/asr_test.dart`：真实下载 VAD、tinylid 和 `en-ru-uk`，识别内置示例，断言文本；流式识别同一段；导入一个 `.gz`。三个平台都跑这同一个测试。
- 用本地库：pubspec 的 `local_build_dir: ../build/out`。

验收：`flutter analyze` 无问题；`flutter build macos --debug`、`flutter build apk --debug`、`flutter build ios --simulator --debug` 成功。真机/模拟器运行由集成阶段做。

## 任务 D：CI、发布、文档

`.github/workflows/`、`tool/`、`README.md`、`README.zh.md`、`CHANGELOG.md`、`RELEASING.md`、`THIRD_PARTY_NOTICES`。

- `ci.yml`（pull_request、main 推送、手动、workflow_call）：macOS runner 编 5 个 Apple 目标，ubuntu 编 3 个 Android 目标，产物上传；macOS 上跑格式、analyze、`dart test`（模型用 actions/cache）、example 的 analyze 与三个平台构建。
- `release.yml`（tag `v*`，或手动 dry run）：校验 tag == pubspec == `release_info.dart` → 调 ci.yml → 打包 8 个 `libtinyasr-<target>.<ext>` + `SHA256SUMS` → 用 CHANGELOG 作说明建 release → 写 `native_hashes.dart` → `dart pub publish`（OIDC，environment `pub.dev`）→ 哈希提交回 main。
- 0.1.0 首发时 pub.dev 上还没有这个包，不能用 OIDC：由维护者本地发布，之后的版本走工作流。

## 集成与发布

1. 逐个审查 A–D 的改动，跑全部测试。
2. 同一个集成测试在 macOS、iOS 模拟器、Android 模拟器上跑通；另查 Android release 包里 3 个 ABI 都有库。
3. 建公开仓库、推送，CI 通过。
4. 打 tag、建 release，写入哈希；去掉本地库后用 release 下载路径重跑测试。
5. `dart pub publish --dry-run` 无警告后发布；再用一个全新的工程从 pub.dev 安装验证。
