# Changelog

## 0.1.0

First release.

- On-device speech recognition with tinyasr (commit `39021c5`) on Android, iOS
  and macOS: whole recordings and live streams, with word timestamps.
- Model store: download the official models (resumable, sha256 checked,
  mirrorable) or import your own files.
- Spoken language detection and optional paragraph breaks.
- WAV decoding and resampling to 16 kHz mono.
- Prebuilt native libraries, downloaded and sha256 checked by the build hook.
