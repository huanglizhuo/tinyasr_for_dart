#!/usr/bin/env bash
# Builds libtinyasr for the given targets into build/out/<target>/.
#
#   native/build.sh <target>...      e.g. native/build.sh macos-arm64 android-arm64
#   native/build.sh apple|android|all
#
# The upstream sources are fetched at the pinned commit without the models
# (a full clone is over 1 GB).
set -euo pipefail
cd "$(dirname "$0")/.."
source native/versions.env

APPLE="macos-arm64 macos-x64 ios-arm64 ios-sim-arm64 ios-sim-x64"
ANDROID="android-arm64 android-arm android-x64"
SRC=build/upstream

fetch() {
  [ "$(git -C $SRC rev-parse HEAD 2>/dev/null)" = "$TINYASR_REV" ] && [ -f $SRC/.complete ] && return
  rm -rf $SRC && mkdir -p $SRC
  git -C $SRC init -q
  git -C $SRC remote add origin https://github.com/dkaraush/tinyasr
  git -C $SRC sparse-checkout set --no-cone /Cargo.toml /LICENSE /src/ /include/
  git -C $SRC fetch -q --depth 1 --filter=blob:none origin "$TINYASR_REV"
  git -C $SRC checkout -q FETCH_HEAD
  touch $SRC/.complete
}

build() {
  local target=$1 triple ext=dylib flags="-C link-arg=-Wl,-headerpad_max_install_names -C link-arg=-Wl,-install_name,@rpath/libtinyasr.dylib"
  export IPHONEOS_DEPLOYMENT_TARGET=$IOS_MIN MACOSX_DEPLOYMENT_TARGET=$MACOS_MIN
  case $target in
    macos-arm64)   triple=aarch64-apple-darwin ;;
    macos-x64)     triple=x86_64-apple-darwin ;;
    ios-arm64)     triple=aarch64-apple-ios ;;
    ios-sim-arm64) triple=aarch64-apple-ios-sim ;;
    ios-sim-x64)   triple=x86_64-apple-ios ;;
    android-arm64) triple=aarch64-linux-android ;;
    android-arm)   triple=armv7-linux-androideabi ;;
    android-x64)   triple=x86_64-linux-android ;;
    *) echo "unknown target: $target" >&2; exit 2 ;;
  esac
  if [[ $target == android-* ]]; then
    ext=so
    # 16 KB pages: required by Google Play on 64-bit devices.
    flags="-C link-arg=-Wl,-soname,libtinyasr.so -C link-arg=-Wl,-z,max-page-size=16384"
    # Upstream's 32-bit ARM kernels are NEON assembly.
    [ "$target" = android-arm ] && flags+=" -C target-feature=+neon"
    local sdk=${ANDROID_HOME:-$HOME/Library/Android/sdk}
    local bin
    bin=$(echo "$sdk/ndk/$NDK_VERSION/toolchains/llvm/prebuilt"/*/bin)
    local cc=$bin/${triple/armv7-/armv7a-}$ANDROID_API-clang
    [ -x "$cc" ] || { echo "NDK $NDK_VERSION not found under $sdk/ndk" >&2; exit 1; }
    local var=${triple//-/_}
    export "CARGO_TARGET_$(echo "$var" | tr a-z A-Z)_LINKER=$cc"
  fi
  rustup target add --toolchain "$RUST_VERSION" "$triple" 2>/dev/null
  # A target directory per target, so that targets can build in parallel.
  RUSTFLAGS="$flags -C strip=symbols --remap-path-prefix=$HOME=~" \
    cargo "+$RUST_VERSION" rustc --release --lib --features c-api --crate-type cdylib \
    --target "$triple" --manifest-path $SRC/Cargo.toml --target-dir "build/cargo/$target"
  mkdir -p "build/out/$target"
  cp "build/cargo/$target/$triple/release/libtinyasr.$ext" "build/out/$target/"
  echo "built build/out/$target/libtinyasr.$ext"
}

targets=()
for arg in "${@:?usage: native/build.sh <target>...|apple|android|all}"; do
  case $arg in
    apple) targets+=($APPLE) ;;
    android) targets+=($ANDROID) ;;
    all) targets+=($APPLE $ANDROID) ;;
    *) targets+=("$arg") ;;
  esac
done
fetch
for t in "${targets[@]}"; do (build "$t"); done
