#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/SDK
archive=build/sdk.zip
if [[ ! -f $archive ]]; then
  curl --retry 3 -fsSL https://github.com/stasel/WebRTC/releases/download/159.0.0/WebRTC-M159.xcframework.zip -o "$archive"
fi
echo "34c3be7fbb40818e1f56215d58998811771692c8324d4583a1237ecc6fbaffa7  $archive" | shasum -a 256 -c -
if [[ ! -d build/SDK/WebRTC.xcframework ]]; then ditto -x -k "$archive" build/SDK; fi

# Embedded GGUF + mtmd multimodal vision engine (official ggml-org/llama.cpp b13712)
llama_archive=build/llama-b13712-xcframework.zip
if [[ ! -f $llama_archive ]]; then
  curl --retry 3 -fsSL https://github.com/ggml-org/llama.cpp/releases/download/b13712/llama-b13712-xcframework.zip -o "$llama_archive"
fi
echo "1575601ad1f097c7f301b9b342842203a3c3e32a5409ffe65fe4145ec62177db  $llama_archive" | shasum -a 256 -c -
if [[ ! -d build/SDK/llama.xcframework ]]; then
  rm -rf build/SDK/llama-tmp
  mkdir -p build/SDK/llama-tmp
  ditto -x -k "$llama_archive" build/SDK/llama-tmp
  mv build/SDK/llama-tmp/build-apple/llama.xcframework build/SDK/llama.xcframework
  rm -rf build/SDK/llama-tmp
fi
