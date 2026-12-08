#!/bin/bash
# Builds whisper.cpp (pinned) with Metal into one self-contained dylib for KeyNav's voice typing:
# Vendor/whisper/lib/libkeynav-whisper.dylib. Only the knw_* functions (Scripts/whisper-shim/knw.c)
# are exported, so whisper.cpp's private copy of ggml never clashes with llama.cpp's ggml, which
# is linked statically into KeyNav. Safe to re-run; skips work that's already done.
set -euo pipefail
TAG="${WHISPER_TAG:-v1.9.6}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/Vendor/whisper.cpp"
OUT="$ROOT/Vendor/whisper"
DYLIB="$OUT/lib/libkeynav-whisper.dylib"
STAMP="$TAG $(shasum "$ROOT/Scripts/whisper-shim/knw.c" "$ROOT/Sources/CWhisper/kn_whisper.h" | shasum | cut -c1-12)"

if [ -f "$DYLIB" ] && [ "$(cat "$OUT/STAMP" 2>/dev/null)" = "$STAMP" ]; then
  echo "whisper.cpp $TAG already built"; exit 0
fi
command -v cmake >/dev/null || { echo "cmake is required (brew install cmake)"; exit 1; }

if [ ! -f "$SRC/CMakeLists.txt" ] || [ "$(cat "$SRC/.keynav-tag" 2>/dev/null)" != "$TAG" ]; then
  rm -rf "$SRC"
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$TAG" https://github.com/ggml-org/whisper.cpp.git "$SRC"
  echo "$TAG" > "$SRC/.keynav-tag"
fi

# Use the SDK and compilers of the selected Xcode (see build-llama.sh).
SDK="$(xcrun --sdk macosx --show-sdk-path)"
CC="$(xcrun -f clang)"; CXX="$(xcrun -f clang++)"
rm -rf "$SRC/build"
cmake -S "$SRC" -B "$SRC/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
  -DCMAKE_OSX_SYSROOT="$SDK" -DCMAKE_C_COMPILER="$CC" -DCMAKE_CXX_COMPILER="$CXX" \
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
  -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_OPENMP=OFF -DGGML_NATIVE=ON \
  -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 >/dev/null
cmake --build "$SRC/build" --config Release --target whisper -j "$(sysctl -n hw.ncpu)" >/dev/null

rm -rf "$OUT"; mkdir -p "$OUT/lib" "$OUT/obj"
"$CC" -O2 -fPIC -isysroot "$SDK" -mmacosx-version-min=14.0 \
  -I "$SRC/include" -I "$SRC/ggml/include" -I "$ROOT/Sources/CWhisper" \
  -c "$ROOT/Scripts/whisper-shim/knw.c" -o "$OUT/obj/knw.o"
printf '_knw_*\n' > "$OUT/obj/exports.txt"
LIBS=$(find "$SRC/build" -name "*.a" | tr '\n' ' ')
# shellcheck disable=SC2086
"$CXX" -dynamiclib -isysroot "$SDK" -mmacosx-version-min=14.0 -o "$DYLIB" \
  -install_name @rpath/libkeynav-whisper.dylib \
  "$OUT/obj/knw.o" -Wl,-force_load,"$SRC/build/src/libwhisper.a" $LIBS \
  -Wl,-exported_symbols_list,"$OUT/obj/exports.txt" \
  -framework Foundation -framework Metal -framework MetalKit -framework Accelerate
echo "$STAMP" > "$OUT/STAMP"
echo "Built whisper.cpp $TAG: $DYLIB"
nm -gU "$DYLIB" | grep -c " _knw_" | xargs echo "exported knw functions:"
