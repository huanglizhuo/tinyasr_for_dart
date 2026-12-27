// Downloads about 40 MB of models on the first run; needs network.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:tinyasr_example/main.dart';
import 'package:tinyasr_for_dart/tinyasr_for_dart.dart';

const _expected = 'ask not what your country can do for you';

String _status(WidgetTester tester) =>
    tester.widget<Text>(find.byKey(const Key('status'))).data!;

/// pumpAndSettle would never settle while a progress bar is animating.
Future<void> _waitFor(WidgetTester tester, String status) async {
  final deadline = DateTime.now().add(const Duration(minutes: 8));
  while (_status(tester) != status) {
    final error = find.byKey(const Key('error'));
    if (error.evaluate().isNotEmpty) {
      fail(tester.widget<SelectableText>(error).data!);
    }
    if (DateTime.now().isAfter(deadline)) {
      fail('Still "${_status(tester)}", not "$status"');
    }
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _tap(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  await tester.ensureVisible(finder);
  await tester.pump(const Duration(milliseconds: 300));
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _downloadIfNeeded(WidgetTester tester) async {
  if (find.byKey(const Key('download')).evaluate().isNotEmpty) {
    await _tap(tester, 'download');
  }
  await _waitFor(tester, 'Ready');
}

String _result(WidgetTester tester) => tester
    .widget<SelectableText>(find.byKey(const Key('result')))
    .textSpan!
    .toPlainText()
    .toLowerCase();

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('downloads, recognizes, streams and imports', (tester) async {
    await tester.pumpWidget(const TinyAsrApp());
    while (_status(tester) == 'Starting…') {
      await tester.pump(const Duration(milliseconds: 100));
    }

    // The sample, with language detection (downloads tinylid too).
    await _tap(tester, 'detect');
    await _downloadIfNeeded(tester);
    await _tap(tester, 'sample');
    await _waitFor(tester, 'Ready');
    expect(_result(tester), contains(_expected));
    expect(
      tester.widget<Text>(find.byKey(const Key('stats'))).data,
      allOf(contains('Detected: English (en)'), contains('RTF')),
    );

    // Take the app down before loading the model a second time.
    await tester.pumpWidget(const SizedBox());

    final support = await getApplicationSupportDirectory();
    final store = ModelStore(Directory('${support.path}/models'));
    final vad = store.installed(ModelCatalog.vad.name)!;

    // The same audio as a live stream, as the microphone would deliver it.
    final wav = await rootBundle.load('assets/jfk.wav');
    final samples = decodeWav(
      wav.buffer.asUint8List(wav.offsetInBytes, wav.lengthInBytes),
    );
    final asr = await TinyAsr.load(
      modelPath: store.installed('en-ru-uk.tzf')!.path,
      vadPath: vad.path,
    );
    try {
      final stream = await asr.startStream(language: 'en');
      var words = <Word>[];
      var partials = 0;
      final done = stream.events.forEach((event) {
        switch (event) {
          case WordsCommitted():
            words.addAll(event.words);
          case WordsReplaced():
            words = [...event.words];
          case WordsPartial():
            partials++;
          case SpeechPause():
            break;
        }
      });
      const step = sampleRate ~/ 10;
      for (var i = 0; i < samples.length; i += step) {
        final end = i + step < samples.length ? i + step : samples.length;
        stream.add(Float32List.sublistView(samples, i, end));
      }
      await stream.finish();
      await done;
      expect(words.text.toLowerCase(), contains(_expected));
      expect(partials, greaterThan(0));
    } finally {
      await asr.dispose();
    }

    // Import of a .gz, into a store of its own to leave the models alone.
    final temp = await Directory.systemTemp.createTemp('tinyasr');
    try {
      final gz = File('${temp.path}/model.onnx.gz');
      await gz.writeAsBytes(gzip.encode(await File(vad.path).readAsBytes()));
      final imported = await ModelStore(Directory('${temp.path}/store'))
          .import(gz.path);
      expect(imported.kind, ModelKind.vad);
      expect(await File(imported.path).length(), await File(vad.path).length());
    } finally {
      await temp.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 15)));
}
