# Changelog

## 0.2.0

- Added Linux (x64, arm64), Windows (x64, arm64) and Web support. Web runs the
  single-threaded WebAssembly build in a dedicated Web Worker (no `dart:ffi`),
  with a browser `ModelStore` backed by fetch, `DecompressionStream` and Cache
  Storage, compatible with both Flutter/Dart JS and Wasm web builds.
- Live streams now bound in-flight requests to one worker chunk at a time, so
  cancelling a fast producer drops queued local audio instead of draining an
  unbounded native queue.
- `LanguageDetector.detect` reads at most the first 60 seconds of audio,
  bounding VAD work and memory on long recordings.
- Worker isolates compute default thread counts and load the native library
  off the caller isolate; Linux and Windows desktop defaults use up to 8 cores
  (big cores on sysfs systems).
- Downloads cancel promptly when a connection stalls and every waiter has
  cancelled; cleanup no longer masks the original error; model header parsing
  does a single bounded read; Windows paths, reserved file names and non-gzip
  import size limits are handled.
- WASM modules built from the pinned upstream commit ship in the package
  (`assets/web/`) and as GitHub release assets.

## 0.1.0

First release.

- On-device speech recognition with tinyasr (commit `39021c5`) on Android, iOS
  and macOS: whole recordings and live streams, with word timestamps.
- Model store: download the official models (resumable, sha256 checked,
  mirrorable) or import your own files.
- Spoken language detection and optional paragraph breaks.
- WAV decoding and resampling to 16 kHz mono.
- Prebuilt native libraries, downloaded and sha256 checked by the build hook.
