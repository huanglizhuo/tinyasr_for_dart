import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';
import 'package:tinyasr_for_dart/src/model_catalog.dart';
import 'package:tinyasr_for_dart/src/model_store.dart';
import 'package:tinyasr_for_dart/src/types.dart';

List<int> le(int v, int n) => [for (var i = 0; i < n; i++) v >> 8 * i & 0xff];
List<int> str(String s) => [...le(utf8.encode(s).length, 2), ...utf8.encode(s)];

/// A TZF header followed by incompressible filler.
Uint8List tzf(List<String> languages, {String magic = 'TZF3', int? count}) {
  final random = Random(1);
  return Uint8List.fromList([
    ...magic.codeUnits,
    ...le(2, 4),
    ...str('shared'),
    ...le(32, 4),
    ...str('n_langs'),
    ...le(count ?? languages.length, 4),
    ...le(languages.length, 4),
    for (final (i, code) in languages.indexed) ...[
      ...str('lang.$i'),
      ...str(code),
    ],
    for (var i = 0; i < 300000; i++) random.nextInt(256),
  ]);
}

final model = tzf(['en', 'ru']);
final packed = Uint8List.fromList(gzip.encode(model));
final half = packed.length ~/ 2;

ModelFile entry({String name = 'xx.tzf', List<int>? bytes, String? sha}) {
  bytes ??= packed;
  return ModelFile(
    name: name,
    kind: ModelKind.speech,
    languages: const [],
    downloadBytes: bytes.length,
    sha256: sha ?? sha256.convert(bytes).toString(),
  );
}

/// Serves [packed], honouring Range.
Future<void> serve(HttpRequest request, {List<int>? body}) async {
  body ??= packed;
  final range = request.headers.value('range');
  final response = request.response;
  var from = 0;
  if (range != null) {
    from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)![1]!);
    if (from >= body.length) {
      response.statusCode = 416;
      return response.close();
    }
    response.statusCode = 206;
    response.headers.set(
      'content-range',
      'bytes $from-${body.length - 1}/${body.length}',
    );
  }
  response.contentLength = body.length - from;
  response.add(body.sublist(from));
  await response.close();
}

/// Sends the first half, then closes the connection or goes silent.
Future<void> breakOff(HttpRequest request, {bool stall = false}) async {
  final socket = await request.response.detachSocket(writeHeaders: false);
  socket.write('HTTP/1.1 200 OK\r\ncontent-length: ${packed.length}\r\n\r\n');
  socket.add(packed.sublist(0, half));
  await socket.flush();
  if (!stall) socket.destroy();
}

void main() {
  late Directory temp;
  late HttpServer server;
  late ModelStore store;
  late Future<void> Function(HttpRequest) handler;
  late List<String?> ranges;
  late List<String> paths;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('store');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    handler = serve;
    ranges = [];
    paths = [];
    server.listen((request) {
      ranges.add(request.headers.value('range'));
      paths.add(request.uri.path);
      handler(request);
    });
    store = ModelStore(
      Directory('${temp.path}/store'),
      // No trailing slash: a mirror given this way must work too.
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}/mirror'),
    );
  });

  tearDown(() async {
    await server.close(force: true);
    temp.deleteSync(recursive: true);
  });

  List<String> files() => store.directory.existsSync()
      ? [for (final f in store.directory.listSync()) f.uri.pathSegments.last]
      : [];
  File part() => File('${store.directory.path}/xx.tzf.gz.part');
  void writePart(List<int> bytes) {
    store.directory.createSync(recursive: true);
    part().writeAsBytesSync(bytes);
  }

  void expectInstalled(InstalledModel m) {
    expect(m.kind, ModelKind.speech);
    expect(m.languages, ['en', 'ru']);
    expect(File(m.path).readAsBytesSync(), model);
    expect(files(), ['xx.tzf']);
  }

  final throwsTinyAsr = throwsA(isA<TinyAsrException>());

  group('download', () {
    test('from a mirror, with progress; then nothing to do', () async {
      final progress = <int>[];
      expectInstalled(
        await store.download(
          entry(),
          onProgress: (received, total) {
            expect(total, packed.length);
            progress.add(received);
          },
        ),
      );
      expect(progress.last, packed.length);
      expect(paths, ['/mirror/xx.tzf.gz']);
      expectInstalled(await store.download(entry()));
      expect(paths, hasLength(1));
    });

    test('resumes after a dropped connection', () async {
      handler = breakOff;
      await expectLater(store.download(entry()), throwsA(isA<HttpException>()));
      final have = part().lengthSync();
      expect(have, inInclusiveRange(1, half));
      expect(store.list(), isEmpty);
      handler = serve;
      expectInstalled(await store.download(entry()));
      expect(ranges.last, 'bytes=$have-');
    });

    test('a stalled connection times out and keeps the .part', () async {
      handler = (r) => breakOff(r, stall: true);
      await runZoned(
        () => expectLater(
          store.download(entry()),
          throwsA(isA<TimeoutException>()),
        ),
        zoneValues: {#tinyasrStallTimeout: const Duration(milliseconds: 300)},
      );
      expect(part().lengthSync(), greaterThan(0));
    });

    test(
      'cancel interrupts a stalled connection well before stall timeout',
      () async {
        handler = (r) => breakOff(r, stall: true);
        await runZoned(() async {
          final token = CancelToken();
          final watch = Stopwatch()..start();
          final checked = expectLater(
            store
                .download(entry(), cancel: token)
                .timeout(const Duration(seconds: 3)),
            throwsA(isA<CancelledException>()),
          );
          await Future<void>.delayed(const Duration(milliseconds: 500));
          token.cancel();
          await checked;
          expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
          expect(part().existsSync(), isTrue);
          expect(part().lengthSync(), greaterThan(0));
        }, zoneValues: {#tinyasrStallTimeout: const Duration(seconds: 30)});
      },
    );

    test('delete interrupts a stalled connection promptly', () async {
      handler = (r) => breakOff(r, stall: true);
      await runZoned(() async {
        final failed = expectLater(
          store.download(entry()).timeout(const Duration(seconds: 3)),
          throwsA(isA<CancelledException>()),
        );
        await Future<void>.delayed(const Duration(milliseconds: 500));
        final watch = Stopwatch()..start();
        await store.delete('xx.tzf').timeout(const Duration(seconds: 3));
        expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
        await failed;
        expect(files(), isEmpty);
      }, zoneValues: {#tinyasrStallTimeout: const Duration(seconds: 30)});
    });

    test('follows a redirect, keeping Range', () async {
      writePart(packed.sublist(0, 100));
      handler = (r) => r.uri.path.startsWith('/cdn')
          ? serve(r)
          : r.response.redirect(
              // Another origin, as with HuggingFace's CDN.
              Uri.parse('http://localhost:${server.port}/cdn/file'),
            );
      expectInstalled(await store.download(entry()));
      expect(ranges, ['bytes=100-', 'bytes=100-']);
    });

    test('server without Range support', () async {
      writePart(List.filled(100, 7));
      handler = (r) async {
        r.response.add(packed);
        await r.response.close();
      };
      expectInstalled(await store.download(entry()));
      expect(ranges, ['bytes=100-']);
    });

    test('416 and a wrong Content-Range start over', () async {
      for (final status in [416, 206]) {
        writePart(List.filled(100, 7));
        ranges.clear();
        handler = (r) async {
          if (r.headers.value('range') == null) return serve(r);
          r.response.statusCode = status;
          r.response.headers.set('content-range', 'bytes 0-9/10');
          await r.response.close();
        };
        expectInstalled(await store.download(entry()));
        expect(ranges, ['bytes=100-', null]);
        await store.delete('xx.tzf');
      }
    });

    test('a complete .part needs no request', () async {
      writePart(packed);
      expectInstalled(await store.download(entry()));
      expect(ranges, isEmpty);
    });

    test('cancel between chunks, then resume', () async {
      handler = (r) async {
        r.response.contentLength = packed.length;
        r.response.add(packed.sublist(0, half));
        await r.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        r.response.add(packed.sublist(half));
        await r.response.close();
      };
      final token = CancelToken();
      await expectLater(
        store.download(
          entry(),
          cancel: token,
          onProgress: (_, _) => token.cancel(),
        ),
        throwsA(isA<CancelledException>()),
      );
      // Waits for the cancelled download to finish, then resumes it.
      handler = serve;
      expectInstalled(await store.download(entry()));
      expect(ranges.last, startsWith('bytes='));
    });

    test('checksum failure deletes the .part', () async {
      await expectLater(store.download(entry(sha: '0' * 64)), throwsTinyAsr);
      expect(files(), isEmpty);
    });

    test('error status, oversized and short bodies', () async {
      handler = (r) async {
        r.response.statusCode = 404;
        await r.response.close();
      };
      await expectLater(store.download(entry()), throwsTinyAsr);

      handler = (r) => serve(r, body: [...packed, 0]);
      await expectLater(store.download(entry()), throwsTinyAsr);
      expect(files(), isEmpty);

      handler = (r) => serve(r, body: packed.sublist(0, half));
      await expectLater(store.download(entry()), throwsTinyAsr);
      expect(part().lengthSync(), half);
    });

    test('concurrent calls download once; one can cancel alone', () async {
      final token = CancelToken()..cancel();
      final late = CancelToken();
      final first = store.download(entry());
      final second = store.download(entry(), cancel: late);
      final cancelled = expectLater(second, throwsA(isA<CancelledException>()));
      late.cancel();
      expectInstalled(await first);
      await cancelled;
      expect(ranges, hasLength(1));
      await expectLater(
        store.download(entry(), cancel: token),
        throwsA(isA<CancelledException>()),
      );
    });

    test('delete during a download cancels it', () async {
      final result = expectLater(
        store.download(entry()),
        throwsA(isA<CancelledException>()),
      );
      await store.delete('xx.tzf');
      await result;
      expect(files(), isEmpty);
    });

    test('a name cannot leave the directory', () async {
      await expectLater(store.download(entry(name: '../x')), throwsTinyAsr);
      expect(ranges, isEmpty);
    });
  });

  group('import', () {
    String source(String name, List<int> bytes) =>
        (File('${temp.path}/$name')..writeAsBytesSync(bytes)).path;

    test('gzip or not, detected by content', () async {
      for (final (name, bytes) in [
        ('xx.tzf.gz', packed),
        ('xx.tzf', packed),
        ('xx.gz', model),
        ('xx', model),
      ]) {
        expectInstalled(await store.import(source(name, bytes)));
      }
    });

    test('other kinds get the standard name', () async {
      final kinds = {
        ModelCatalog.vad: [8, 8, 0x12, 6, ...'silero'.codeUnits, 0x3a, 0],
        ModelCatalog.paragraphs: [...'TPAR4'.codeUnits, 0, 0, 0, 1],
        ModelCatalog.languageId: [...'TLID'.codeUnits, 1, 0, 0, 0],
      };
      for (final MapEntry(key: known, value: bytes) in kinds.entries) {
        final got = await store.import(source('any.bin', bytes));
        expect(got.kind, known.kind);
        expect(
          got.path,
          '${store.directory.path}${Platform.pathSeparator}${known.name}',
        );
        expect(got.languages, isEmpty);
      }
      expect(store.list(), hasLength(3));
    });

    test('bad files leave nothing behind and keep the old model', () async {
      await store.import(source('xx.tzf', model));
      final badCrc = [...packed]..[packed.length - 6] ^= 1;
      final header = model.sublist(0, 40);
      for (final bytes in <List<int>>[
        [],
        'hello, this is not a model'.codeUnits,
        gzip.encode('hello'.codeUnits),
        packed.sublist(0, half),
        packed.sublist(0, packed.length - 1),
        packed.sublist(0, packed.length - 8),
        packed.sublist(0, 5),
        badCrc,
        header,
        tzf(['en'], magic: 'TZF2'),
        tzf(['en'], count: 2),
        tzf(['en'], count: 0x7fffffff),
        [...'TZF3'.codeUnits, ...le(0xffffffff, 4), ...le(0xffff, 2)],
      ]) {
        await expectLater(
          store.import(source('xx.tzf', bytes)),
          throwsTinyAsr,
          reason: '${bytes.length} bytes',
        );
        expectInstalled(store.installed('xx.tzf')!);
      }
    });

    test('missing file', () async {
      await expectLater(
        store.import('${temp.path}/none'),
        throwsA(isA<FileSystemException>()),
      );
      expect(files(), isEmpty);
    });

    const real = '.cache/models/en-ru-uk.tzf';
    test('the real en-ru-uk model', () async {
      final got = await store.import(real);
      expect(got.languages, ['en', 'ru', 'uk']);
      expect(File(got.path).lengthSync(), File(real).lengthSync());
    }, skip: File(real).existsSync() ? false : 'no $real');
  });

  test('list, installed, delete', () async {
    expect(store.list(), isEmpty);
    store.directory.createSync(recursive: true);
    void put(String name, List<int> bytes) =>
        File('${store.directory.path}/$name').writeAsBytesSync(bytes);
    put('b.tzf', model);
    put('a.tzf', model);
    put('c.tzf.gz.part', model);
    put('.tmp-d.tzf', model);
    put('notes.txt', [1, 2, 3]);
    put('../outside.tzf', model);

    expect(
      [
        for (final m in store.list())
          m.path.replaceAll(r'\', '/').split('/').last,
      ],
      ['a.tzf', 'b.tzf'],
    );
    expect(store.installed('a.tzf'), isNotNull);
    for (final name in ['../outside.tzf', '..', '', 'notes.txt', 'no.tzf']) {
      expect(store.installed(name), isNull, reason: name);
    }
    await expectLater(store.delete('../outside.tzf'), throwsTinyAsr);
    expect(File('${temp.path}/outside.tzf').existsSync(), isTrue);

    for (final name in [
      'CON.tzf',
      'con',
      'Prn.gz',
      'AUX',
      'nul.tzf',
      'COM1.tzf',
      'lpt9',
      'trailing.',
      'trailing ',
    ]) {
      expect(store.installed(name), isNull, reason: name);
      await expectLater(store.delete(name), throwsTinyAsr, reason: name);
    }

    put('a.tzf.gz.part', [1]);
    await store.delete('a.tzf');
    await store.delete('c.tzf');
    await store.delete('never.tzf');
    expect(files(), unorderedEquals(['b.tzf', '.tmp-d.tzf', 'notes.txt']));
  });
}
