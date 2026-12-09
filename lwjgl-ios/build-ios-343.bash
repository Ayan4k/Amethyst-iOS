#!/bin/bash
# Build LWJGL 3.4.3 iOS (arm64, iphoneos) natives for Amethyst.
# Adapted from AngelAuraMC/lwjgl3 ci_build_ios.bash. Expects ./lwjgl3 to be an
# LWJGL 3.4.3 checkout with lwjgl-ios/lwjgl-3.4.3-ios.patch already applied.
set -euo pipefail
cd "$(dirname "$0")/../lwjgl3"

export LIBFFI_VERSION=3.5.2
export LWJGL_BUILD_ARCH=arm64
LWJGL_NATIVE=bin/libs/native/macos/$LWJGL_BUILD_ARCH/org/lwjgl
mkdir -p "$LWJGL_NATIVE"

# --- libffi built against the iphoneos SDK ---
if [ ! -d libffi ]; then
  curl -fsSL -o libffi.tar.gz "https://github.com/libffi/libffi/releases/download/v$LIBFFI_VERSION/libffi-$LIBFFI_VERSION.tar.gz"
  tar xf libffi.tar.gz
  mv "libffi-$LIBFFI_VERSION" libffi
fi
(
  cd libffi
  sed -i'.bak' -e '/\(64_platform\)/! s/build_target(ios_/#build_target(ios_/g' generate-darwin-source-and-headers.py
  python3 generate-darwin-source-and-headers.py --only-ios
  mv generate-darwin-source-and-headers.py.bak generate-darwin-source-and-headers.py
  xcodebuild -arch arm64 -sdk iphoneos -target libffi-iOS || echo "libffi xcodebuild exit: $?"
)
cp libffi/build/Release-iphoneos/libffi.a "$LWJGL_NATIVE/"

# --- skip regenerating bindings, the tag ships generated sources ---
mkdir -p bin/classes/generator bin/classes/templates/META-INF
touch bin/classes/generator/touch.txt bin/classes/generator/generated-touch.txt bin/classes/templates/touch.txt

ant -version
yes | ant init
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
  -Dbinding.shaderc=false \
  -Dbinding.spng=false \
  -Dbinding.spvc=false \
  -Dbinding.sse=false \
  -Dbinding.tinyexr=false \
  -Dbinding.tinyfd=true \
  -Dbinding.tootle=false \
  -Dbinding.vulkan=true \
  -Dbinding.vma=true \
  -Dbinding.xxhash=false \
  -Dbinding.yoga=false \
  -Dbinding.zstd=false \
  -Dbuild.type=release/3.4.3 \
  -Djavadoc.skip=true \
  -Dnashorn.args="--no-deprecation-warning" \
  -Djdk25=true \
  compile compile-native

# --- collect the natives Amethyst ships ---
rm -rf bin/out
mkdir bin/out
find "$LWJGL_NATIVE" -name 'liblwjgl*.dylib' -exec cp {} bin/out/ \;
if [ -f "$LWJGL_NATIVE/freetype/libfreetype.dylib" ]; then
  vtool -arch arm64 -set-build-version 2 14.0 16.0 -replace -output bin/out/libfreetype.dylib "$LWJGL_NATIVE/freetype/libfreetype.dylib"
  install_name_tool \
    -change /System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation /System/Library/Frameworks/CoreFoundation.framework/CoreFoundation \
    -change /System/Library/Frameworks/CoreGraphics.framework/Versions/A/CoreGraphics /System/Library/Frameworks/CoreGraphics.framework/CoreGraphics \
    -change /System/Library/Frameworks/CoreText.framework/Versions/A/CoreText /System/Library/Frameworks/CoreText.framework/CoreText \
    bin/out/libfreetype.dylib
fi

echo "collected:"
ls -la bin/out
