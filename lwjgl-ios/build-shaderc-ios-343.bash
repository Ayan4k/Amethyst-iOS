#!/bin/bash
# Build the LWJGL 3.4.3 shaderc native (libshaderc.dylib) for iOS arm64 (iphoneos).
# LWJGL ships one native for this module: libshaderc.dylib, which carries shaderc,
# glslang and SPIRV-Tools and exports both the shaderc_* and spv* entry points.
# The fork's bundled libshaderc.dylib is missing the spv* API, which is what
# Minecraft 26.4 needs in PipelineValidator.validateSPIRV.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/lwjgl-ios/out"
mkdir -p "$OUT"
cd "$ROOT"

if [ ! -d lwjgl3 ]; then
  git clone --depth 1 --branch 3.4.3 https://github.com/LWJGL/lwjgl3.git lwjgl3
fi
cd lwjgl3

curl -fsSL -o /tmp/lwjgl-3.4.3-ios.patch \
  "https://raw.githubusercontent.com/Ayan4k/Amethyst-iOS/lwjgl343-ios/lwjgl-ios/lwjgl-3.4.3-ios.patch"
git apply -p1 /tmp/lwjgl-3.4.3-ios.patch
echo "[shaderc-ios] patch applied"

export LWJGL_BUILD_ARCH=arm64
LWJGL_NATIVE="bin/libs/native/macos/$LWJGL_BUILD_ARCH/org/lwjgl"
mkdir -p "$LWJGL_NATIVE"

# LWJGL 3.4.3 binds ffi_call_plan_alloc/free/invoke/size, which live in LWJGL's
# own libffi fork, not in the upstream libffi release. Build the fork.
LIBFFI_REPO=https://github.com/LWJGL-CI/libffi.git
LIBFFI_COMMIT=dcd0bd813e20de474c9a7f8d1ebae6445bcf2c45
if [ ! -d libffi ]; then
  git clone "$LIBFFI_REPO" libffi
  git -C libffi checkout --detach "$LIBFFI_COMMIT"
fi
(
  cd libffi
  if [ ! -x ./configure ]; then ./autogen.sh; fi
  sed -i'.bak' -e '/\(64_platform\)/! s/build_target(ios_/#build_target(ios_/g' generate-darwin-source-and-headers.py
  python3 generate-darwin-source-and-headers.py --only-ios
  mv generate-darwin-source-and-headers.py.bak generate-darwin-source-and-headers.py
  xcodebuild -arch arm64 -sdk iphoneos -target libffi-iOS || echo "libffi xcodebuild exit: $?"
)
if [ ! -f libffi/build/Release-iphoneos/libffi.a ]; then
  echo "[shaderc-ios] FAIL: libffi/build/Release-iphoneos/libffi.a was not produced"
  exit 1
fi
cp libffi/build/Release-iphoneos/libffi.a "$LWJGL_NATIVE/"
if ! xcrun nm -g "$LWJGL_NATIVE/libffi.a" 2>/dev/null | grep -q '_ffi_call_plan_alloc'; then
  echo "[shaderc-ios] FAIL: the built libffi.a has no ffi_call_plan_alloc (wrong libffi source)"
  exit 1
fi
echo "[shaderc-ios] libffi.a has the call-plan API"

mkdir -p bin/classes/generator bin/classes/templates/META-INF
touch bin/classes/generator/touch.txt bin/classes/generator/generated-touch.txt bin/classes/templates/touch.txt

ant -version
# `yes` closes the pipe when ant finishes, and with pipefail that non-zero
# status aborts the script even though ant succeeded. Guard the pipelines only.
set +o pipefail
yes | ant init
set -o pipefail
set +o pipefail
yes | ant -Dplatform.macos=true \
  -Dbinding.assimp=false \
  -Dbinding.bgfx=false \
  -Dbinding.cuda=false \
  -Dbinding.egl=false \
  -Dbinding.fmod=false \
  -Dbinding.harfbuzz=false \
  -Dbinding.hwloc=false \
  -Dbinding.jawt=false \
  -Dbinding.jemalloc=false \
  -Dbinding.ktx=false \
  -Dbinding.libdivide=false \
  -Dbinding.llvm=false \
  -Dbinding.lmdb=false \
  -Dbinding.lz4=false \
  -Dbinding.meow=false \
  -Dbinding.meshoptimizer=false \
  -Dbinding.mimalloc=false \
  -Dbinding.msdfgen=false \
  -Dbinding.nfd=false \
  -Dbinding.nuklear=false \
  -Dbinding.odbc=false \
  -Dbinding.openal=false \
  -Dbinding.opengles=false \
  -Dbinding.opencl=false \
  -Dbinding.openvr=false \
  -Dbinding.openxr=false \
  -Dbinding.opus=false \
  -Dbinding.par=false \
  -Dbinding.remotery=false \
  -Dbinding.renderdoc=false \
  -Dbinding.rpmalloc=false \
  -Dbinding.sdl=false \
  -Dbinding.shaderc=true \
  -Dbinding.spng=false \
  -Dbinding.spvc=false \
  -Dbinding.sse=false \
  -Dbinding.tinyexr=false \
  -Dbinding.tinyfd=false \
  -Dbinding.tootle=false \
  -Dbinding.vulkan=false \
  -Dbinding.vma=false \
  -Dbinding.xxhash=false \
  -Dbinding.yoga=false \
  -Dbinding.zstd=false \
  -Dbuild.type=release/3.4.3 \
  -Djavadoc.skip=true \
  -Dnashorn.args="--no-deprecation-warning" \
  -Djdk25=true \
  compile compile-native
set -o pipefail

echo "[shaderc-ios] looking for built dylibs"
find "$LWJGL_NATIVE" -name 'libshaderc*.dylib' -o -name 'libSPIRV*.dylib' -o -name 'libglslang*.dylib' | tee /tmp/found.txt
while IFS= read -r f; do cp "$f" "$OUT/"; done < /tmp/found.txt

LIB="$OUT/libshaderc.dylib"
if [ ! -f "$LIB" ]; then
  echo "[shaderc-ios] FAIL: libshaderc.dylib was not produced"
  exit 1
fi
install_name_tool -id "@rpath/libshaderc.dylib" "$LIB" || true
echo "[shaderc-ios] exports check"
xcrun nm -gU "$LIB" | grep -E 'spvSoftwareVersionString|spvContextCreate|shaderc_compile_into_spv' || {
  echo "[shaderc-ios] FAIL: required symbols are not exported"; exit 1; }
echo "[shaderc-ios] ok"
ls -la "$OUT"
