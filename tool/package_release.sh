#!/usr/bin/env bash
# Copies build/out/<target>/libtinyasr.<ext> to <out_dir> under the release
# asset names hook/build.dart downloads, and writes SHA256SUMS. All targets of
# native/build.sh must be present.
#
#   tool/package_release.sh <out_dir>
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:?usage: tool/package_release.sh <out_dir>}
mkdir -p "$out"

assets=()
for target in macos-arm64 macos-x64 ios-arm64 ios-sim-arm64 ios-sim-x64 \
  android-arm64 android-arm android-x64; do
  ext=dylib
  [[ $target == android-* ]] && ext=so
  cp "build/out/$target/libtinyasr.$ext" "$out/libtinyasr-$target.$ext"
  assets+=("libtinyasr-$target.$ext")
done

cd "$out"
if command -v sha256sum >/dev/null; then
  sha256sum "${assets[@]}" >SHA256SUMS
else
  shasum -a 256 "${assets[@]}" >SHA256SUMS
fi
cat SHA256SUMS
