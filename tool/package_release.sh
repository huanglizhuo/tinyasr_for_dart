#!/usr/bin/env bash
# Copies build/out/<target>/libtinyasr.<ext> to <out_dir> under the release
# asset names hook/build.dart downloads, and writes SHA256SUMS. All native
# targets of native/build.sh must be present; wasm is included when built.
#
#   tool/package_release.sh <out_dir>
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:?usage: tool/package_release.sh <out_dir>}
mkdir -p "$out"

assets=()
for target in macos-arm64 macos-x64 ios-arm64 ios-sim-arm64 ios-sim-x64 \
  android-arm64 android-arm android-x64 linux-x64 linux-arm64 \
  windows-x64 windows-arm64; do
  case $target in
    android-*|linux-*) ext=so ;;
    windows-*) ext=dll ;;
    *) ext=dylib ;;
  esac
  cp "build/out/$target/libtinyasr.$ext" "$out/libtinyasr-$target.$ext"
  assets+=("libtinyasr-$target.$ext")
done

if [[ -f build/out/wasm/tinyasr.wasm && -f build/out/wasm/tinyasr-relaxed.wasm ]]; then
  cp build/out/wasm/tinyasr.wasm build/out/wasm/tinyasr-relaxed.wasm "$out/"
  assets+=(tinyasr.wasm tinyasr-relaxed.wasm)
fi

cd "$out"
if command -v sha256sum >/dev/null; then
  sha256sum "${assets[@]}" >SHA256SUMS
else
  shasum -a 256 "${assets[@]}" >SHA256SUMS
fi
cat SHA256SUMS
