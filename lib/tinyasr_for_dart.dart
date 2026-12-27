/// On-device speech recognition with [tinyasr](https://github.com/dkaraush/tinyasr).
library;

export 'src/audio.dart';
export 'src/engine.dart'
    if (dart.library.js_interop) 'src/engine_web.dart'
    show TinyAsr, SpeechStream, LanguageDetector;
export 'src/model_catalog.dart';
export 'src/model_store.dart'
    if (dart.library.js_interop) 'src/model_store_web.dart'
    show ModelStore, InstalledModel;
export 'src/types.dart';
