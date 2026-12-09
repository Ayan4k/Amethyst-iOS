#!/bin/bash
# Build libshaderc.dylib for iOS arm64 (iphoneos) straight from shaderc sources.
#
# LWJGL never compiles shaderc for Apple platforms: its macOS build only downloads
# a prebuilt libshaderc.dylib (config/macos/build.xml: update-dependency module="shaderc"),
# and that prebuilt does not export the SPIRV-Tools C API (spvContextCreate,
# spvSoftwareVersionString) that Minecraft 26.4 calls from its SPIR-V pipeline
# validator. So we build one dylib ourselves: shaderc + glslang + SPIRV-Tools,
# statically combined, with every object forced into the shared library.
#
# The configure step is iterated inside this script: several known flag sets are
# tried in order and the first one that both configures and builds wins, so a
# single run tests more than one configuration.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/lwjgl-ios/out"
mkdir -p "$OUT"
cd "$ROOT"

SHADERC_TAG="${SHADERC_TAG:-v2026.5}"
MIN_IOS="${MIN_IOS:-15.0}"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "[shaderc-ios] SDK: $SDK"
echo "[shaderc-ios] shaderc tag: $SHADERC_TAG"

if [ ! -d shaderc ]; then
  git clone --depth 1 --branch "$SHADERC_TAG" https://github.com/google/shaderc.git shaderc
fi
cd shaderc

echo "[shaderc-ios] syncing shaderc third-party deps (glslang, SPIRV-Tools, SPIRV-Headers)"
python3 utils/git-sync-deps

COMMON=(
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_SYSTEM_NAME=iOS
  -DCMAKE_OSX_SYSROOT=iphoneos
  -DCMAKE_OSX_ARCHITECTURES=arm64
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS"
)

# Known-good set: no install/export skipping anywhere. Passing
# -DSHADERC_SKIP_INSTALL=ON makes glslang emit an export set whose SPIRV-Tools-opt
# dependency is excluded, and CMake generate fails before anything compiles.
BASE=(
  -DSHADERC_SKIP_TESTS=ON
  -DSHADERC_SKIP_EXAMPLES=ON
  -DSHADERC_SKIP_EXECUTABLES=ON
  -DSHADERC_SKIP_COPYRIGHT_CHECK=ON
  -DSHADERC_ENABLE_WERROR_COMPILE=OFF
  -DENABLE_GLSLANG_BINARIES=OFF
  -DGLSLANG_TESTS=OFF
  -DSPIRV_SKIP_EXECUTABLES=ON
  -DSPIRV_SKIP_TESTS=ON
  -DSPIRV_WERROR=OFF
)

attempt() {
  local name="$1"; shift
  echo "[shaderc-ios] attempt $name: configure"
  rm -rf build-ios
  if ! cmake -S . -B build-ios "${COMMON[@]}" "$@" > "/tmp/cfg-$name.log" 2>&1; then
    echo "[shaderc-ios] attempt $name: CONFIGURE FAILED"
    tail -25 "/tmp/cfg-$name.log" || true
    return 1
  fi
  echo "[shaderc-ios] attempt $name: configure ok, building shaderc_combined"
  if ! cmake --build build-ios --target shaderc_combined -- -j 4 > "/tmp/build-$name.log" 2>&1; then
    echo "[shaderc-ios] attempt $name: BUILD FAILED"
    tail -40 "/tmp/build-$name.log" || true
    return 1
  fi
  echo "[shaderc-ios] attempt $name: build ok"
  return 0
}

USED=""
if attempt 1 "${BASE[@]}"; then
  USED=1
elif attempt 2 "${BASE[@]}" -DGLSLANG_ENABLE_INSTALL=ON -DSKIP_SPIRV_TOOLS_INSTALL=OFF; then
  USED=2
elif attempt 3 "${BASE[@]}" -DSHADERC_SKIP_INSTALL=ON -DGLSLANG_ENABLE_INSTALL=ON -DSKIP_SPIRV_TOOLS_INSTALL=OFF -DCMAKE_CXX_FLAGS=-Wno-error; then
  USED=3
fi
if [ -z "$USED" ]; then
  echo "[shaderc-ios] FAIL: every configuration set failed"
  exit 1
fi
echo "[shaderc-ios] configuration set used: $USED"

COMBINED="$(find build-ios -name 'libshaderc_combined.a' | head -1)"
if [ -z "$COMBINED" ] || [ ! -f "$COMBINED" ]; then
  echo "[shaderc-ios] FAIL: libshaderc_combined.a was not produced"
  exit 1
fi
echo "[shaderc-ios] combined archive: $COMBINED ($(stat -f%z "$COMBINED") bytes)"

echo "[shaderc-ios] linking libshaderc.dylib"
xcrun clang++ \
  -arch arm64 \
  -isysroot "$SDK" \
  -miphoneos-version-min="$MIN_IOS" \
  -dynamiclib \
  -o "$OUT/libshaderc.dylib" \
  -Wl,-force_load,"$COMBINED" \
  -Wl,-install_name,@rpath/libshaderc.dylib \
  -lc++

LIB="$OUT/libshaderc.dylib"
file "$LIB" || true
ls -l "$LIB"

echo "[shaderc-ios] exports check"
xcrun nm -gU "$LIB" > /tmp/shaderc-syms.txt || true
missing=0
for sym in spvSoftwareVersionString spvContextCreate shaderc_compile_into_spv; do
  if grep -q "$sym" /tmp/shaderc-syms.txt; then
    echo "[shaderc-ios]   ok: $sym"
  else
    echo "[shaderc-ios]   MISSING: $sym"
    missing=1
  fi
done
if [ "$missing" -ne 0 ]; then
  echo "[shaderc-ios] FAIL: required symbols are not exported"
  echo "[shaderc-ios] spv* exported: $(grep -c ' _spv' /tmp/shaderc-syms.txt || true)"
  echo "[shaderc-ios] shaderc_* exported: $(grep -c ' _shaderc_' /tmp/shaderc-syms.txt || true)"
  head -20 /tmp/shaderc-syms.txt || true
  exit 1
fi
echo "[shaderc-ios] ok"
