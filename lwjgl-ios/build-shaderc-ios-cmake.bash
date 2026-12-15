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

# Fallback export patch: shaderc's visibility.h only gives the C API default
# visibility when the library is built as a shared library. Everything here is a
# static archive that we force into a dylib, so make the export macro
# unconditional on non-Windows platforms.
VIS=libshaderc/include/shaderc/visibility.h
if [ -f "$VIS" ] && ! grep -q SHADERC_FORCE_EXPORT "$VIS"; then
  echo "[shaderc-ios] patching $VIS with SHADERC_FORCE_EXPORT"
  python3 - "$VIS" <<'PATCHEOF'
import sys
path = sys.argv[1]
src = open(path).read()
block = (
    "\n// SHADERC_FORCE_EXPORT: force the shaderc C API to default visibility so the\n"
    "// symbols survive being linked out of a static archive into a dylib.\n"
    "#if !defined(_WIN32)\n"
    "#undef SHADERC_EXPORT\n"
    "#define SHADERC_EXPORT __attribute__((visibility(\"default\")))\n"
    "#endif\n"
)
idx = src.rfind("#endif")
src = src[:idx] + block + src[idx:]
open(path, "w").write(src)
PATCHEOF
else
  echo "[shaderc-ios] visibility.h already exports the C API (or is missing)"
fi

# Primary export fix, at the source: compile the shaderc C API target with
# SHADERC_SHAREDLIB + SHADERC_IMPLEMENTATION so visibility.h tags every public
# function with default visibility even though the target is a static archive.
LCM=libshaderc/CMakeLists.txt
if grep -q 'target_compile_definitions(shaderc PRIVATE' "$LCM" 2>/dev/null; then
  echo "[shaderc-ios] $LCM already defines the shaderc export macros"
else
  if ! grep -q '^shaderc_default_compile_options(shaderc)$' "$LCM" 2>/dev/null; then
    echo "[shaderc-ios] FAIL: could not find the shaderc target anchor in $LCM"
    exit 1
  fi
  echo "[shaderc-ios] patching $LCM to define SHADERC_SHAREDLIB and SHADERC_IMPLEMENTATION"
  python3 - "$LCM" <<'CMAKEPATCHEOF'
import sys
path = sys.argv[1]
lines = open(path).read().split("\n")
anchor = "shaderc_default_compile_options(shaderc)"
out = []
patched = False
for line in lines:
    out.append(line)
    if not patched and line.strip() == anchor:
        out.extend([
            "target_compile_definitions(shaderc PRIVATE",
            "    SHADERC_SHAREDLIB",
            "    SHADERC_IMPLEMENTATION",
            ")",
        ])
        patched = True
if not patched:
    sys.exit("anchor line not found")
open(path, "w").write("\n".join(out))
CMAKEPATCHEOF
  grep -n -A4 'target_compile_definitions(shaderc PRIVATE' "$LCM"
fi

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
# SHADERC_SHAREDLIB + SHADERC_IMPLEMENTATION make visibility.h export the C API.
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

echo "[shaderc-ios] archive symbol check (before linking)"
xcrun nm -m "$COMBINED" > /tmp/combined-syms.txt || true
line="$(grep -m1 '_shaderc_compile_into_spv$' /tmp/combined-syms.txt || true)"
if [ -z "$line" ]; then
  echo "[shaderc-ios] FAIL: _shaderc_compile_into_spv is not in the combined archive"
  exit 1
fi
case "$line" in
  *"private external"*|*"non-external"*)
    echo "[shaderc-ios] FAIL: _shaderc_compile_into_spv is not a global symbol in the archive: $line"
    exit 1
    ;;
esac
echo "[shaderc-ios] archive ok: $line"

echo "[shaderc-ios] linking libshaderc.dylib"
xcrun clang++ \
  -arch arm64 \
  -isysroot "$SDK" \
  -miphoneos-version-min="$MIN_IOS" \
  -dynamiclib \
  -o "$OUT/libshaderc.dylib" \
  -Wl,-force_load,"$COMBINED" \
  -Wl,-install_name,@rpath/libshaderc.dylib

LIB="$OUT/libshaderc.dylib"
file "$LIB" || true
ls -l "$LIB"

echo "[shaderc-ios] export check (exact names)"
xcrun nm -gU "$LIB" | awk 'NF>0 {print $NF}' | sort -u > /tmp/exports.txt || true
SYMS="
spvSoftwareVersionString
spvContextCreate
spvContextDestroy
spvValidate
shaderc_compiler_initialize
shaderc_compiler_release
shaderc_compile_options_initialize
shaderc_compile_options_clone
shaderc_compile_options_release
shaderc_compile_into_spv
shaderc_compile_into_spv_assembly
shaderc_compile_into_preprocessed_text
shaderc_assemble_into_spv
shaderc_result_release
shaderc_result_get_length
shaderc_result_get_num_warnings
shaderc_result_get_num_errors
shaderc_result_get_compilation_status
shaderc_result_get_bytes
shaderc_result_get_error_message
shaderc_get_spv_version
shaderc_parse_version_profile
"
missing=""
for sym in $SYMS; do
  if grep -qx "_$sym" /tmp/exports.txt; then
    echo "[shaderc-ios]   ok: $sym"
  else
    echo "[shaderc-ios]   MISSING: $sym"
    missing="$missing $sym"
  fi
done
if [ -n "$missing" ]; then
  echo "[shaderc-ios] FAIL: required symbols are not exported:$missing"
  echo "[shaderc-ios] spv* exported: $(grep -c '^_spv' /tmp/exports.txt || true)"
  echo "[shaderc-ios] shaderc_* exported: $(grep -c '^_shaderc_' /tmp/exports.txt || true)"
  exit 1
fi

echo "[shaderc-ios] dylib dependencies"
otool -L "$LIB" | tail -n +2 | awk '{print $1}' > /tmp/deps.txt
cat /tmp/deps.txt
bad="$(grep -vE '^(@rpath/libshaderc\.dylib|/usr/lib/libc\+\+\.1\.dylib|/usr/lib/libSystem\.B\.dylib)$' /tmp/deps.txt || true)"
if [ -n "$bad" ]; then
  echo "[shaderc-ios] FAIL: unexpected dependencies (allowed: @rpath/libshaderc.dylib, /usr/lib/libc++.1.dylib, /usr/lib/libSystem.B.dylib):"
  echo "$bad"
  exit 1
fi
echo "[shaderc-ios] dependencies ok"

echo "[shaderc-ios] platform check"
otool -l "$LIB" | grep -A4 'LC_BUILD_VERSION' > /tmp/buildversion.txt || true
cat /tmp/buildversion.txt
platform="$(grep -m1 'platform' /tmp/buildversion.txt | awk '{print $2}' || true)"
if [ "$platform" != "2" ]; then
  echo "[shaderc-ios] FAIL: LC_BUILD_VERSION platform is '$platform', expected 2 (iOS)"
  exit 1
fi
echo "[shaderc-ios] platform ok: iOS (2)"

echo "[shaderc-ios] advisory: diff against names LWJGL 3.4.3 binds (this block never fails the build)"
set +e
JAR=/tmp/lwjgl-shaderc-3.4.3.jar
if ! curl -fsSL -o "$JAR" "https://repo1.maven.org/maven2/org/lwjgl/lwjgl-shaderc/3.4.3/lwjgl-shaderc-3.4.3.jar"; then
  echo "[shaderc-ios] diff: curl failed to download the LWJGL shaderc jar"
else
  rm -rf /tmp/lwjglsh; mkdir -p /tmp/lwjglsh
  if ! unzip -o -q "$JAR" 'org/lwjgl/util/shaderc/*' -d /tmp/lwjglsh; then
    echo "[shaderc-ios] diff: unzip failed on the shaderc jar"
  else
    if ! strings /tmp/lwjglsh/org/lwjgl/util/shaderc/*.class 2>/dev/null | grep -E '^(shaderc|spv)[a-z0-9_]+$' | sort -u > /tmp/lwjgl-bound.txt; then
      echo "[shaderc-ios] diff: strings/grep/sort pipeline over the class files failed"
    else
      echo "[shaderc-ios] diff: class files yield $(wc -l < /tmp/lwjgl-bound.txt | tr -d ' ') candidate names (typedefs and enums included)"
      cp /tmp/lwjgl-bound.txt /tmp/lwjgl-funcs.txt
      LINUX_JAR=/tmp/lwjgl-shaderc-linux.jar
      if curl -fsSL -o "$LINUX_JAR" "https://repo1.maven.org/maven2/org/lwjgl/lwjgl-shaderc/3.4.3/lwjgl-shaderc-3.4.3-natives-linux.jar"; then
        rm -rf /tmp/lwjl; mkdir -p /tmp/lwjl
        if unzip -o -q "$LINUX_JAR" 'linux/*' -d /tmp/lwjl; then
          SO="$(find /tmp/lwjl -name 'libshaderc.so' | head -1)"
          if [ -n "$SO" ]; then
            strings -a "$SO" | sort -u > /tmp/so-strings.txt
            comm -12 /tmp/lwjgl-bound.txt /tmp/so-strings.txt > /tmp/lwjgl-funcs.txt
            echo "[shaderc-ios] diff: narrowed to $(wc -l < /tmp/lwjgl-funcs.txt | tr -d ' ') names that LWJGL's own linux build also carries"
          else
            echo "[shaderc-ios] diff: libshaderc.so not found in the linux natives jar, comparing the full candidate list"
          fi
        else
          echo "[shaderc-ios] diff: unzip failed on the linux natives jar, comparing the full candidate list"
        fi
      else
        echo "[shaderc-ios] diff: curl failed for the linux natives jar, comparing the full candidate list"
      fi
      sed 's/^_//' /tmp/exports.txt | sort -u > /tmp/exports-noscores.txt
      comm -23 /tmp/lwjgl-funcs.txt /tmp/exports-noscores.txt > /tmp/lwjgl-missing.txt
      if [ -s /tmp/lwjgl-missing.txt ]; then
        echo "[shaderc-ios] diff: informational only, these names are not exported by this dylib:"
        cat /tmp/lwjgl-missing.txt
      else
        echo "[shaderc-ios] diff: every such name is exported by this dylib"
      fi
    fi
  fi
fi
set -e
echo "[shaderc-ios] diff finished (advisory)"

echo "[shaderc-ios] ok"
