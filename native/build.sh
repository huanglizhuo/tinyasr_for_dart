#!/usr/bin/env bash
# Builds libtinyasr for the given targets into build/out/<target>/.
#
#   native/build.sh <target>...      e.g. native/build.sh macos-arm64 android-arm64
#   native/build.sh apple|android|linux|windows|wasm|all
#
# The upstream sources are fetched at the pinned commit without the models
# (a full clone is over 1 GB).
set -euo pipefail
# Keep git sparse-checkout patterns like /Cargo.toml out of MSYS path rewriting.
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")/.."
source native/versions.env

APPLE="macos-arm64 macos-x64 ios-arm64 ios-sim-arm64 ios-sim-x64"
ANDROID="android-arm64 android-arm android-x64"
LINUX="linux-x64 linux-arm64"
WINDOWS="windows-x64 windows-arm64"
SRC=build/upstream
SPARSE=(/Cargo.toml /LICENSE /src/ /include/ /web/wasm/)

fetch() {
  if [ "$(git -C $SRC rev-parse HEAD 2>/dev/null)" = "$TINYASR_REV" ] &&
    [ -f $SRC/.complete ] && [ -f $SRC/web/wasm/Cargo.toml ]; then
    return
  fi
  if [ -d $SRC/.git ] && [ "$(git -C $SRC rev-parse HEAD 2>/dev/null)" = "$TINYASR_REV" ]; then
    git -C $SRC sparse-checkout set --no-cone "${SPARSE[@]}"
    git -C $SRC checkout -q "$TINYASR_REV"
  else
    rm -rf $SRC && mkdir -p $SRC
    git -C $SRC init -q
    git -C $SRC remote add origin https://github.com/dkaraush/tinyasr
    git -C $SRC sparse-checkout set --no-cone "${SPARSE[@]}"
    git -C $SRC fetch -q --depth 1 --filter=blob:none origin "$TINYASR_REV"
    git -C $SRC checkout -q FETCH_HEAD
  fi
  [ -f "$SRC/Cargo.toml" ] || { echo "upstream fetch produced no Cargo.toml" >&2; exit 1; }
  touch $SRC/.complete
}

build_wasm() {
  rustup target add --toolchain "$RUST_VERSION" wasm32-unknown-unknown
  # CARGO_PROFILE_RELEASE_TRIM_PATHS needs nightly Cargo at this Rust version.
  local remap="--remap-path-prefix=$PWD=."
  mkdir -p build/out/wasm
  RUSTFLAGS="-C target-feature=+simd128 $remap" \
    cargo "+$RUST_VERSION" rustc --release --lib --crate-type cdylib \
      --target wasm32-unknown-unknown --manifest-path $SRC/web/wasm/Cargo.toml \
      --target-dir build/cargo/wasm
  cp build/cargo/wasm/wasm32-unknown-unknown/release/tinyasr_web.wasm \
    build/out/wasm/tinyasr.wasm
  RUSTFLAGS="-C target-feature=+simd128,+relaxed-simd $remap" \
    cargo "+$RUST_VERSION" rustc --release --lib --crate-type cdylib \
      --target wasm32-unknown-unknown --manifest-path $SRC/web/wasm/Cargo.toml \
      --target-dir build/cargo/wasm-relaxed
  cp build/cargo/wasm-relaxed/wasm32-unknown-unknown/release/tinyasr_web.wasm \
    build/out/wasm/tinyasr-relaxed.wasm
  echo "built build/out/wasm/tinyasr.wasm and tinyasr-relaxed.wasm"
}

build() {
  local target=$1 triple ext=dylib src_name flags="-C link-arg=-Wl,-headerpad_max_install_names -C link-arg=-Wl,-install_name,@rpath/libtinyasr.dylib"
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
    linux-x64)     triple=x86_64-unknown-linux-gnu ;;
    linux-arm64)   triple=aarch64-unknown-linux-gnu ;;
    windows-x64)   triple=x86_64-pc-windows-msvc ;;
    windows-arm64) triple=aarch64-pc-windows-msvc ;;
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
  elif [[ $target == linux-* ]]; then
    ext=so
    flags="-C link-arg=-Wl,-soname,libtinyasr.so"
    if [ "$target" = linux-arm64 ] &&
      [ -z "${CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER:-}" ] &&
      [ "$(uname -sm)" != "Linux aarch64" ] && [ "$(uname -sm)" != "Linux arm64" ] &&
      command -v aarch64-linux-gnu-gcc >/dev/null; then
      export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=aarch64-linux-gnu-gcc
    fi
  elif [[ $target == windows-* ]]; then
    ext=dll
    flags=
    src_name=tinyasr.dll
  fi
  rustup target add --toolchain "$RUST_VERSION" "$triple" 2>/dev/null
  # A target directory per target, so that targets can build in parallel.
  RUSTFLAGS="$flags -C strip=symbols --remap-path-prefix=$HOME=~" \
    cargo "+$RUST_VERSION" rustc --release --lib --features c-api --crate-type cdylib \
    --target "$triple" --manifest-path $SRC/Cargo.toml --target-dir "build/cargo/$target"
  mkdir -p "build/out/$target"
  cp "build/cargo/$target/$triple/release/${src_name:-libtinyasr.$ext}" "build/out/$target/libtinyasr.$ext"
  echo "built build/out/$target/libtinyasr.$ext"
}

targets=()
for arg in "${@:?usage: native/build.sh <target>...|apple|android|linux|windows|wasm|all}"; do
  case $arg in
    apple) targets+=($APPLE) ;;
    android) targets+=($ANDROID) ;;
    linux) targets+=($LINUX) ;;
    windows) targets+=($WINDOWS) ;;
    # Desktop targets in all need their matching host toolchains; wasm stays separate.
    all) targets+=($APPLE $ANDROID $LINUX $WINDOWS) ;;
    wasm) targets+=(wasm) ;;
    *) targets+=("$arg") ;;
  esac
done
fetch
for t in "${targets[@]}"; do
  if [ "$t" = wasm ]; then (build_wasm); else (build "$t"); fi
done
