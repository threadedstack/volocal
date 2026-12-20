#!/usr/bin/env bash
# Ensures vendor/llama.swift/llama.xcframework -> ~/Library/Caches/volocal/llama-b10549-with-sim.xcframework.
# That xcframework = the official llama.cpp b10549 ios-arm64 + macOS slices (checksum-verified zip, the
# iPhone binary is byte-identical to upstream) + an iOS Simulator slice built from the same tag with
# llama.cpp's own build-xcframework.sh. Needs CMake >= 4 (brew install cmake) for Xcode 27.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TAG=b10549; SUM=636709d4a7b49ac7f2ed6dc8a4de3f278c257cac7248fe40d6a513f671e4bff4
C="$HOME/Library/Caches/volocal"; OUT="$C/llama-$TAG-with-sim.xcframework"
LINK="$ROOT/vendor/llama.swift/llama.xcframework"
if [ ! -f "$OUT/Info.plist" ]; then
  mkdir -p "$C"; cd "$C"
  [ -f "llama-$TAG-xcframework.zip" ] || curl -sfL -o "llama-$TAG-xcframework.zip" "https://github.com/ggml-org/llama.cpp/releases/download/$TAG/llama-$TAG-xcframework.zip"
  [ "$(shasum -a 256 "llama-$TAG-xcframework.zip" | cut -c1-64)" = "$SUM" ] || { echo "checksum mismatch for llama-$TAG-xcframework.zip" >&2; exit 1; }
  rm -rf official && mkdir official && (cd official && unzip -q "../llama-$TAG-xcframework.zip")
  [ -d "llama.cpp-$TAG" ] || git clone -q --depth 1 --branch "$TAG" https://github.com/ggml-org/llama.cpp.git "llama.cpp-$TAG"
  (cd "llama.cpp-$TAG" && rm -rf build-ios-sim build-apple && ./build-xcframework.sh ios-sim > "$C/llama-sim-build.log" 2>&1) || { tail -20 "$C/llama-sim-build.log"; exit 1; }
  O="$C/official/build-apple/llama.xcframework"; S="$C/llama.cpp-$TAG/build-apple/llama.xcframework"
  xcodebuild -create-xcframework -framework "$O/ios-arm64/llama.framework" -framework "$O/macos-arm64_x86_64/llama.framework" \
    -framework "$S/ios-arm64_x86_64-simulator/llama.framework" -output "$OUT" >/dev/null
  cmp "$O/ios-arm64/llama.framework/llama" "$OUT/ios-arm64/llama.framework/llama"
fi
[ "$(readlink "$LINK" 2>/dev/null)" = "$OUT" ] || { rm -rf "$LINK"; ln -s "$OUT" "$LINK"; }
echo "$LINK -> $OUT"
