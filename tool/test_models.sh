#!/usr/bin/env bash
# Fetches the models the tests need into .cache/models (about 70 MB).
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .cache/models
base=https://huggingface.co/TelegramMessenger/TinyASR/resolve/7a22af6ecb5b28aab96afb92be6b528b079a4d7d/models
for name in en-ru-uk.tzf silero_vad.onnx tinypar.tpar tinylid.bin; do
  file=.cache/models/$name
  [ -f "$file" ] && continue
  curl -fsSL --retry 3 "$base/$name.gz" | gunzip > "$file.part"
  mv "$file.part" "$file"
done
