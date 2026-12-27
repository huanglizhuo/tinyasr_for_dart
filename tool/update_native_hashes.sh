#!/usr/bin/env bash
# Writes lib/src/native_hashes.dart from the SHA256SUMS of a release. A shell
# script so it runs without triggering the build hook, which would download
# libraries using the previous release's hashes in a clean checkout.
#
#   tool/update_native_hashes.sh <SHA256SUMS>
set -euo pipefail
sums=${1:?usage: tool/update_native_hashes.sh <SHA256SUMS>}
file=$(dirname "$0")/../lib/src/native_hashes.dart

entries=
for target in macos-arm64 macos-x64 ios-arm64 ios-sim-arm64 ios-sim-x64 \
  android-arm64 android-arm android-x64 linux-x64 linux-arm64 \
  windows-x64 windows-arm64; do
  case $target in
    android-*|linux-*) ext=so ;;
    windows-*) ext=dll ;;
    *) ext=dylib ;;
  esac
  hash=$(awk -v name="libtinyasr-$target.$ext" '$2 == name { print $1 }' "$sums")
  if [[ ! $hash =~ ^[0-9a-f]{64}$ ]]; then
    echo "error: $sums has no single sha256 for libtinyasr-$target.$ext" >&2
    exit 1
  fi
  # Split over two lines as `dart format` does.
  entries+="  '$target':"$'\n'"      '$hash',"$'\n'
done

cat >"$file" <<DART
// Written by tool/update_native_hashes.sh. Do not edit.

/// sha256 of the release asset \`libtinyasr-<target>.<ext>\` per target.
const Map<String, String> nativeHashes = {
$entries};
DART
echo "wrote $file"
