import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:hooks/hooks.dart';
import 'package:tinyasr_for_dart/src/native_hashes.dart';
import 'package:tinyasr_for_dart/src/release_info.dart';

/// Bundles libtinyasr: a local build when the `local_build_dir` user-define
/// has one for the target, else the prebuilt release asset (sha256 checked).
void main(List<String> args) => build(args, (input, output) async {
  if (!input.config.buildCodeAssets) return;
  final code = input.config.code;
  final target = _target(code);
  final ext = switch (code.targetOS) {
    OS.android || OS.linux => 'so',
    OS.windows => 'dll',
    _ => 'dylib',
  };

  Uri? library;
  final localDir = input.userDefines.path('local_build_dir');
  if (localDir != null) {
    final file = File.fromUri(
      Directory.fromUri(localDir).uri.resolve('$target/libtinyasr.$ext'),
    );
    // Also when missing: building it later must rerun this hook.
    output.dependencies.add(file.uri);
    if (file.existsSync()) library = file.uri;
  }
  library ??= await _download(
    input.outputDirectoryShared,
    target,
    'libtinyasr.$ext',
  );

  output.assets.code.add(
    CodeAsset(
      package: input.packageName,
      name: 'src/ffi/bindings.g.dart',
      linkMode: DynamicLoadingBundled(),
      file: library,
    ),
  );
});

/// The `<target>` of `build/out/<target>/` and of the release asset names.
String _target(CodeConfig code) {
  final os = code.targetOS, arch = code.targetArchitecture;
  final simulator =
      os == OS.iOS && code.iOS.targetSdk == IOSSdk.iPhoneSimulator;
  return switch ((os, arch)) {
    (OS.macOS, Architecture.arm64) => 'macos-arm64',
    (OS.macOS, Architecture.x64) => 'macos-x64',
    (OS.iOS, Architecture.arm64) => simulator ? 'ios-sim-arm64' : 'ios-arm64',
    (OS.iOS, Architecture.x64) when simulator => 'ios-sim-x64',
    (OS.android, Architecture.arm64) => 'android-arm64',
    (OS.android, Architecture.arm) => 'android-arm',
    (OS.android, Architecture.x64) => 'android-x64',
    (OS.linux, Architecture.x64) => 'linux-x64',
    (OS.linux, Architecture.arm64) => 'linux-arm64',
    (OS.windows, Architecture.x64) => 'windows-x64',
    (OS.windows, Architecture.arm64) => 'windows-arm64',
    _ => throw BuildError(
      message:
          'tinyasr_for_dart does not support ${os.name} ${arch.name} '
          '(Android, iOS, macOS, Linux and Windows only).',
    ),
  };
}

Future<Uri> _download(Uri cacheDir, String target, String fileName) async {
  final expected = nativeHashes[target];
  if (expected == null) {
    throw BuildError(
      message:
          'tinyasr_for_dart $packageVersion has no prebuilt library for '
          '$target. Build it with `native/build.sh $target` in a checkout of '
          'https://github.com/$releaseRepo and point the hooks.user_defines.'
          'tinyasr_for_dart.local_build_dir user-define at its build/out.',
    );
  }
  final dir = Directory.fromUri(cacheDir.resolve('$target/'));
  final file = File.fromUri(dir.uri.resolve(fileName));
  if (file.existsSync() && _sha256(file) == expected) return file.uri;

  final url = Uri.parse(
    'https://github.com/$releaseRepo/releases/download/v$packageVersion/'
    '${fileName.replaceFirst('.', '-$target.')}',
  );
  dir.createSync(recursive: true);
  final part = File('${file.path}.$pid.part');
  final client = HttpClient()..findProxy = HttpClient.findProxyFromEnvironment;
  try {
    final response = await (await client.getUrl(url)).close();
    if (response.statusCode != 200) {
      throw InfraError(
        message: 'Downloading $url failed: HTTP ${response.statusCode}.',
      );
    }
    await response.pipe(part.openWrite());
    final actual = _sha256(part);
    if (actual != expected) {
      throw BuildError(message: '$url has sha256 $actual, not $expected.');
    }
    part.renameSync(file.path);
  } on IOException catch (e) {
    throw InfraError(message: 'Downloading $url failed: $e');
  } finally {
    client.close(force: true);
    if (part.existsSync()) part.deleteSync();
  }
  return file.uri;
}

String _sha256(File file) => sha256.convert(file.readAsBytesSync()).toString();
