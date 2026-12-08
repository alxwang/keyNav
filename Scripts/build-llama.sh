#!/bin/bash
# Builds llama.cpp (pinned) as static libraries with Metal for KeyNav's local translator.
# Output: Vendor/llama/{lib,include}. Safe to re-run; skips work that's already done.
set -euo pipefail
TAG="${LLAMA_TAG:-b12977}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/Vendor/llama.cpp"
OUT="$ROOT/Vendor/llama"

if [ -f "$OUT/lib/libllama.a" ] && [ "$(cat "$OUT/TAG" 2>/dev/null)" = "$TAG" ]; then
  echo "llama.cpp $TAG already built"; exit 0
fi
command -v cmake >/dev/null || { echo "cmake is required (brew install cmake)"; exit 1; }

if [ ! -d "$SRC/.git" ] || [ "$(git -C "$SRC" describe --tags --exact-match 2>/dev/null)" != "$TAG" ]; then
  rm -rf "$SRC"
  git clone --quiet --depth 1 --branch "$TAG" https://github.com/ggml-org/llama.cpp.git "$SRC"
fi

# Use the SDK that matches the selected Xcode's compiler and linker. CMake otherwise may pick the
# Command Line Tools SDK, which can be newer than Xcode's linker understands.
SDK="$(xcrun --sdk macosx --show-sdk-path)"
rm -rf "$SRC/build"
cmake -S "$SRC" -B "$SRC/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
  -DCMAKE_OSX_SYSROOT="$SDK" -DCMAKE_C_COMPILER="$(xcrun -f clang)" -DCMAKE_CXX_COMPILER="$(xcrun -f clang++)" \
  -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_OPENMP=OFF -DGGML_NATIVE=ON \
  -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_SERVER=OFF -DLLAMA_BUILD_TOOLS=OFF \
  -DLLAMA_CURL=OFF -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 >/dev/null
cmake --build "$SRC/build" --config Release --target llama -j "$(sysctl -n hw.ncpu)" >/dev/null

rm -rf "$OUT"; mkdir -p "$OUT/lib" "$OUT/include"
find "$SRC/build" -name "*.a" -exec cp {} "$OUT/lib/" \;
cp "$SRC/include/"*.h "$SRC/ggml/include/"*.h "$OUT/include/"
echo "$TAG" > "$OUT/TAG"
echo "Built llama.cpp $TAG:"; ls "$OUT/lib"
