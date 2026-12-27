# TinyASR demo

On-device speech recognition with `tinyasr_for_dart` on Android, iOS and macOS:
choose a language, download the model (about 40 MB), then recognize the built-in
sample, a WAV file or the microphone. Own model files (`.tzf`, `.onnx`, `.tpar`,
`.bin`, optionally `.gz`) can be imported.

The app uses the native libraries in `../build/out` (built by
`../native/build.sh`); without them the build downloads the release libraries.

```sh
flutter run -d macos
flutter test                                              # unit test
flutter test integration_test/asr_test.dart -d <device>   # downloads models
```
