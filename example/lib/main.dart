import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart' show rootBundle;
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:tinyasr_for_dart/tinyasr_for_dart.dart';

import 'audio_chunks.dart';
import 'language_dialog.dart';
import 'languages.dart';

void main() => runApp(const TinyAsrApp());

const _defaultModel = 'en-ru-uk.tzf';

class TinyAsrApp extends StatelessWidget {
  const TinyAsrApp({super.key});

  static ThemeData _theme(Brightness brightness) => ThemeData(
    colorScheme: ColorScheme.fromSeed(
      seedColor: Colors.indigo,
      brightness: brightness,
    ),
  );

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'TinyASR',
    theme: _theme(Brightness.light),
    darkTheme: _theme(Brightness.dark),
    home: const HomePage(),
  );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _mirror = TextEditingController();

  Directory? _directory;
  List<InstalledModel> _installed = [];

  String _model = _defaultModel;
  String _language = 'en';
  bool _paragraphs = false;
  bool _detect = false;

  /// What is running now; null when idle. Only one operation at a time.
  String? _activity = 'Starting…';
  CancelToken? _cancel;
  double? _progress;
  String? _error;
  String? _note;
  String? _stats;
  List<Word> _words = [];
  List<Word> _partial = [];

  // The loaded engines, kept until another model or option needs replacing them.
  TinyAsr? _asr;
  String? _asrKey;
  LanguageDetector? _detector;
  AudioRecorder? _recorder;

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void dispose() {
    _cancel?.cancel();
    _mirror.dispose();
    // Ends a live stream; disposing the engines ends everything else.
    _recorder?.dispose().ignore();
    _asr?.dispose().ignore();
    _detector?.dispose().ignore();
    super.dispose();
  }

  Future<void> _init() async {
    try {
      final support = await getApplicationSupportDirectory();
      _directory = Directory('${support.path}/models');
      _refresh();
    } catch (e) {
      _error = '$e';
    }
    if (mounted) setState(() => _activity = null);
  }

  ModelStore get _store => ModelStore(_directory!);

  String _name(InstalledModel model) => File(model.path).uri.pathSegments.last;

  void _refresh() => _installed = _store.list();

  InstalledModel? _find(String name) =>
      _installed.where((m) => _name(m) == name).firstOrNull;

  /// The files the current choices need and the store lacks.
  List<ModelFile> get _missing => [
    for (final model in [
      ...ModelCatalog.speech.where((m) => m.name == _model),
      ModelCatalog.vad,
      if (_paragraphs) ModelCatalog.paragraphs,
      if (_detect) ModelCatalog.languageId,
    ])
      if (_find(model.name) == null) model,
  ];

  bool get _idle => _activity == null && _directory != null;
  bool get _ready => _idle && _missing.isEmpty && _find(_model) != null;

  void _update(VoidCallback change) {
    if (mounted) setState(change);
  }

  Future<void> _run(
    String activity,
    Future<void> Function(CancelToken cancel) operation,
  ) async {
    if (!_idle) return;
    final cancel = CancelToken();
    setState(() {
      _activity = activity;
      _cancel = cancel;
      _progress = null;
      _error = null;
      _note = null;
    });
    try {
      await operation(cancel);
    } on CancelledException {
      _note = 'Cancelled';
    } catch (e) {
      _error = '$e';
    }
    try {
      _refresh();
    } catch (e) {
      _error ??= '$e';
    }
    _update(() {
      _activity = null;
      _cancel = null;
      _progress = null;
    });
  }

  Uri? _mirrorUrl() {
    var text = _mirror.text.trim();
    if (text.isEmpty) return null;
    if (!text.endsWith('/')) text = '$text/';
    final url = Uri.tryParse(text);
    if (url == null ||
        !(url.isScheme('http') || url.isScheme('https')) ||
        url.host.isEmpty) {
      throw const FormatException('The mirror must be an http(s) URL.');
    }
    return url;
  }

  Future<void> _download() => _run('Downloading…', (cancel) async {
    final store = ModelStore(_directory!, baseUrl: _mirrorUrl());
    final missing = _missing;
    final total = missing.fold(0, (sum, m) => sum + m.downloadBytes);
    var done = 0;
    for (final model in missing) {
      cancel.throwIfCancelled();
      await store.download(
        model,
        cancel: cancel,
        onProgress: (received, _) =>
            _update(() => _progress = (done + received) / total),
      );
      done += model.downloadBytes;
    }
  });

  Future<void> _unload() async {
    final asr = _asr, detector = _detector;
    _asr = null;
    _asrKey = null;
    _detector = null;
    await asr?.dispose();
    await detector?.dispose();
  }

  Future<TinyAsr> _engine() async {
    final model = _find(_model)!.path;
    final paragraphs = _paragraphs
        ? _find(ModelCatalog.paragraphs.name)!.path
        : null;
    final key = '$model|$paragraphs';
    if (_asrKey == key) return _asr!;
    final old = _asr;
    _asr = null;
    _asrKey = null;
    await old?.dispose();
    final asr = await TinyAsr.load(
      modelPath: model,
      vadPath: _find(ModelCatalog.vad.name)!.path,
      paragraphModelPath: paragraphs,
    );
    if (!mounted) {
      await asr.dispose();
      throw const CancelledException();
    }
    _asrKey = key;
    return _asr = asr;
  }

  /// The language of [samples] among those of [asr], as one of its codes.
  Future<String> _detectLanguage(TinyAsr asr, Float32List samples) async {
    var detector = _detector;
    if (detector == null) {
      detector = await LanguageDetector.load(
        modelPath: _find(ModelCatalog.languageId.name)!.path,
        vadPath: _find(ModelCatalog.vad.name)!.path,
      );
      if (!mounted) {
        await detector.dispose();
        throw const CancelledException();
      }
      _detector = detector;
    }
    // The detector and the model may differ in the script suffix ("zh-Hans").
    String base(String code) => code.split(RegExp('[-_]')).first;
    final spoken = asr.languages.map(base).toSet();
    final candidates = [
      for (final code in detector.languages)
        if (spoken.contains(base(code))) code,
    ];
    if (candidates.isEmpty) {
      throw const TinyAsrException(
        'The language detector knows none of the languages of this model.',
      );
    }
    final minute = sampleRate * 60;
    final found = await detector.detect(
      samples.length > minute
          ? Float32List.sublistView(samples, 0, minute)
          : samples,
      candidates: candidates,
    );
    if (found == null) throw const TinyAsrException('No speech found.');
    final matches = [
      for (final code in [_language, ...asr.languages])
        if (asr.languages.contains(code) && base(code) == base(found.code))
          code,
    ];
    return asr.languages.contains(found.code) ? found.code : matches.first;
  }

  void _clearResult() => _update(() {
    _words = [];
    _partial = [];
    _stats = null;
  });

  Future<void> _recognize(Future<Uint8List?> Function() read) =>
      _run('Reading audio…', (cancel) async {
        final bytes = await read();
        if (bytes == null) return;
        _clearResult();
        final samples = await compute(decodeWav, bytes);
        cancel.throwIfCancelled();
        _update(() => _activity = 'Loading model…');
        final asr = await _engine();
        cancel.throwIfCancelled();
        final watch = Stopwatch()..start();
        var language = _language;
        if (_detect) {
          _update(() => _activity = 'Detecting language…');
          language = await _detectLanguage(asr, samples);
          cancel.throwIfCancelled();
        }
        _update(() => _activity = 'Recognizing…');
        final words = await asr.transcribe(
          samples,
          language: language,
          cancel: cancel,
          onProgress: (progress, found) => _update(() {
            _progress = progress;
            _words = [..._words, ...found];
          }),
        );
        final seconds = watch.elapsedMicroseconds / 1e6;
        final audio = samples.length / sampleRate;
        _words = words;
        _stats = [
          if (_detect) 'Detected: ${languageLabel(language)}',
          '${audio.toStringAsFixed(1)} s of audio',
          '${seconds.toStringAsFixed(2)} s elapsed',
          if (audio > 0) 'RTF ${(seconds / audio).toStringAsFixed(3)}',
        ].join(' · ');
      });

  Future<void> _sample() => _recognize(() async {
    final data = await rootBundle.load('assets/jfk.wav');
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  });

  Future<void> _pickWav() =>
      _recognize(() async => (await FilePicker.pickFile())?.readAsBytes());

  Future<void> _listen() => _run('Loading model…', (cancel) async {
    final recorder = _recorder ??= AudioRecorder();
    if (!await recorder.hasPermission()) {
      throw const TinyAsrException(
        'Microphone access was denied. Allow it in the system settings.',
      );
    }
    _clearResult();
    final asr = await _engine();
    cancel.throwIfCancelled();
    final speech = await asr.startStream(language: _language);
    var samples = 0;
    final watch = Stopwatch();
    try {
      final events = speech.events.forEach(_onEvent);
      // Awaited after the recording; an earlier error must not be "unhandled".
      events.ignore();
      final audio = await recorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: sampleRate,
          numChannels: 1,
        ),
      );
      watch.start();
      _update(() => _activity = 'Listening…');
      final whole = WholeSamples();
      await for (final chunk in audio) {
        final floats = pcm16ToFloat(whole.add(chunk));
        samples += floats.length;
        speech.add(floats);
      }
      _update(() => _activity = 'Recognizing…');
      await speech.finish();
      await events;
    } catch (_) {
      await recorder.stop();
      await speech.cancel();
      rethrow;
    }
    _stats =
        '${(samples / sampleRate).toStringAsFixed(1)} s of audio · '
        '${(watch.elapsedMilliseconds / 1000).toStringAsFixed(1)} s elapsed';
  });

  void _onEvent(SpeechEvent event) => _update(() {
    switch (event) {
      case WordsCommitted(:final words):
        _words = [..._words, ...words];
        _partial = [];
      case WordsReplaced(:final words):
        _words = words;
        _partial = [];
      case WordsPartial(:final words):
        _partial = words;
      case SpeechPause():
        break;
    }
  });

  Future<void> _stopListening() async {
    try {
      // Ends the audio stream, which lets _listen finish.
      await _recorder?.stop();
    } catch (e) {
      _update(() => _error = '$e');
    }
  }

  Future<void> _import() => _run('Importing…', (_) async {
    final file = await FilePicker.pickFile();
    if (file == null) return;
    try {
      final path = file.path;
      if (path == null) {
        throw const TinyAsrException('The picked file is not on this device.');
      }
      // The import may replace a loaded file.
      await _unload();
      final model = await _store.import(path);
      _note = 'Imported ${_name(model)}';
      if (model.kind == ModelKind.speech && model.languages.isNotEmpty) {
        _model = _name(model);
        _language = model.languages.first;
      }
    } finally {
      // The pickers of phones leave a copy of the file in the cache.
      if (Platform.isAndroid || Platform.isIOS) {
        await FilePicker.clearTemporaryFiles();
      }
    }
  });

  Future<void> _delete(String name) => _run('Deleting…', (_) async {
    await _unload();
    await _store.delete(name);
    if (name == _model && !ModelCatalog.speech.any((m) => m.name == name)) {
      _model = _defaultModel;
      _language = 'en';
    }
  });

  Future<void> _chooseLanguage() async {
    final choice = await showLanguageDialog(context, [
      for (final model in ModelCatalog.speech)
        for (final code in model.languages) (model: model.name, code: code),
      // Models the user imported.
      for (final model in _installed)
        if (model.kind == ModelKind.speech &&
            !ModelCatalog.speech.any((m) => m.name == _name(model)))
          for (final code in model.languages) (model: _name(model), code: code),
    ]);
    if (choice == null || !_idle) return;
    _update(() {
      _model = choice.model;
      _language = choice.code;
      _error = null;
      _note = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final missing = _directory == null ? <ModelFile>[] : _missing;
    final missingBytes = missing.fold(0, (sum, m) => sum + m.downloadBytes);
    final status =
        _activity ??
        (_error != null
            ? 'Error'
            : missing.isEmpty && _find(_model) != null
            ? 'Ready'
            : 'Not installed');
    final listening = _activity == 'Listening…';
    final committed = _words.text;
    final all = [..._words, ..._partial].text;

    return Scaffold(
      appBar: AppBar(title: const Text('TinyASR')),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [
                  OutlinedButton.icon(
                    key: const Key('language'),
                    onPressed: _idle ? _chooseLanguage : null,
                    icon: const Icon(Icons.language),
                    label: Text(
                      'Language: ${languageLabel(_language)} · $_model',
                    ),
                  ),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      status,
                      key: const Key('status'),
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  if (_activity != null)
                    LinearProgressIndicator(
                      value: _progress,
                      semanticsLabel: _activity,
                    ),
                  if (_error != null)
                    SelectableText(
                      _error!,
                      key: const Key('error'),
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  if (_note != null) Text(_note!),
                  if (_idle && missing.isNotEmpty)
                    FilledButton.icon(
                      key: const Key('download'),
                      onPressed: _download,
                      icon: const Icon(Icons.download),
                      label: Text(
                        'Download ${(missingBytes / 1e6).toStringAsFixed(0)} MB',
                      ),
                    ),
                  if (_cancel != null &&
                      const [
                        'Downloading…',
                        'Reading audio…',
                        'Loading model…',
                        'Detecting language…',
                        'Recognizing…',
                      ].contains(_activity))
                    OutlinedButton(
                      key: const Key('cancel'),
                      onPressed: () => _cancel?.cancel(),
                      child: const Text('Cancel'),
                    ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.tonalIcon(
                        key: const Key('sample'),
                        onPressed: _ready ? _sample : null,
                        icon: const Icon(Icons.play_arrow),
                        label: const Text('Recognize sample'),
                      ),
                      FilledButton.tonalIcon(
                        key: const Key('pickFile'),
                        onPressed: _ready ? _pickWav : null,
                        icon: const Icon(Icons.audio_file),
                        label: const Text('Pick WAV file'),
                      ),
                      FilledButton.tonalIcon(
                        key: const Key('mic'),
                        onPressed: listening
                            ? _stopListening
                            : _ready
                            ? _listen
                            : null,
                        icon: Icon(listening ? Icons.stop : Icons.mic),
                        label: Text(listening ? 'Stop' : 'Microphone'),
                      ),
                    ],
                  ),
                  Card.outlined(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: all.isEmpty
                          ? const Text('Recognized text appears here.')
                          : SelectableText.rich(
                              key: const Key('result'),
                              TextSpan(
                                style: theme.textTheme.bodyLarge,
                                children: [
                                  TextSpan(text: committed),
                                  // Words that may still change.
                                  TextSpan(
                                    text: all.substring(committed.length),
                                    style: TextStyle(
                                      color: theme.colorScheme.primary,
                                      fontStyle: FontStyle.italic,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                    ),
                  ),
                  if (_stats != null) Text(_stats!, key: const Key('stats')),
                  SwitchListTile(
                    key: const Key('detect'),
                    title: const Text('Detect the language first'),
                    subtitle: const Text(
                      'Sample and files only, among the languages of the model',
                    ),
                    value: _detect,
                    onChanged: _idle
                        ? (on) => setState(() => _detect = on)
                        : null,
                  ),
                  SwitchListTile(
                    key: const Key('paragraphs'),
                    title: const Text('Paragraph model'),
                    subtitle: const Text('Adds line and paragraph breaks'),
                    value: _paragraphs,
                    onChanged: _idle
                        ? (on) => setState(() => _paragraphs = on)
                        : null,
                  ),
                  TextField(
                    key: const Key('mirror'),
                    controller: _mirror,
                    enabled: _idle,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: 'Mirror base URL (optional)',
                      hintText: '${ModelCatalog.baseUrl}',
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  Text('Installed models', style: theme.textTheme.titleMedium),
                  if (_installed.isEmpty) const Text('None yet.'),
                  for (final model in _installed)
                    ListTile(
                      title: Text(_name(model)),
                      subtitle: Text(
                        [model.kind.name, ...model.languages].join(' · '),
                      ),
                      trailing: IconButton(
                        key: Key('delete-${_name(model)}'),
                        tooltip: 'Delete ${_name(model)}',
                        icon: const Icon(Icons.delete_outline),
                        onPressed: _idle ? () => _delete(_name(model)) : null,
                      ),
                    ),
                  OutlinedButton.icon(
                    key: const Key('import'),
                    onPressed: _idle ? _import : null,
                    icon: const Icon(Icons.file_open),
                    label: const Text('Import model file'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
