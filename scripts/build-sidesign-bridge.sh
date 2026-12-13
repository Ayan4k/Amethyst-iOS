#!/bin/bash
# Builds MemoryLimitBridge.framework (Swift + SideSign) for the launcher's
# "Memory Limit" settings section and places it in Natives/build/sidesign,
# where CMake links it and the payload step embeds it in the app bundle.
#
# Usage: build-sidesign-bridge.sh <source-dir> <work-dir> <sdk-path>
set -euo pipefail

source_dir="$1"
work_dir="$2"
sdk_path="${3:-$(xcrun --sdk iphoneos --show-sdk-path)}"

package_dir="$source_dir/Natives/memorylimit"
out_dir="$work_dir/sidesign"
framework="$out_dir/MemoryLimitBridge.framework"

echo "[Amethyst] sidesign bridge - start"
mkdir -p "$out_dir"

# SwiftPM cross-compile for device arm64. SideSign's minimum platform is
# iOS 15, so the bridge framework targets iOS 15 even though the launcher
# itself still supports iOS 14; the settings section is only reachable
# where the framework loads.
(
    cd "$package_dir"
    swift build -c release \
        --triple arm64-apple-ios15.0 \
        --sdk "$sdk_path" \
        --product MemoryLimitBridge
)

bin_path="$(cd "$package_dir" && swift build -c release --triple arm64-apple-ios15.0 --sdk "$sdk_path" --show-bin-path)"
dylib="$bin_path/libMemoryLimitBridge.dylib"
if [ ! -f "$dylib" ]; then
    echo "MemoryLimitBridge dylib not found at $dylib" >&2
    ls -la "$bin_path" >&2 || true
    exit 1
fi

rm -rf "$framework"
mkdir -p "$framework"
cp "$dylib" "$framework/MemoryLimitBridge"
install_name_tool -id "@rpath/MemoryLimitBridge.framework/MemoryLimitBridge" "$framework/MemoryLimitBridge"

cat > "$framework/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>MemoryLimitBridge</string>
	<key>CFBundleIdentifier</key>
	<string>org.angelauramc.amethyst.memorylimitbridge</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>MemoryLimitBridge</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>MinimumOSVersion</key>
	<string>15.0</string>
</dict>
</plist>
PLIST

# The launcher resolves the bridge class by name at link time through the
# framework, so prove the Objective-C class symbol is exported.
# Capture the nm output first: piping nm into grep -q lets grep exit on
# the first match, nm then dies with SIGPIPE ("LLVM ERROR: IO failure on
# output stream: Broken pipe") and pipefail fails the whole check even
# though the symbol was found.
bridge_symbols="$(xcrun nm -gU "$framework/MemoryLimitBridge")"
if ! grep -q "OBJC_CLASS_\$_AMEMemoryLimitBridge" <<<"$bridge_symbols"; then
    echo "AMEMemoryLimitBridge class symbol missing from built framework" >&2
    exit 1
fi

# The launcher declares the bridge interface by hand, so also prove every
# selector it calls exists in the built binary. Build 60 crashed on device
# with an unrecognized selector for the sign-in method even though the
# class symbol was present. Selector names live in __objc_methname, so
# check them with strings (captured first, same broken-pipe reason).
bridge_strings="$(strings "$framework/MemoryLimitBridge")"
for selector in \
    "signInWithAppleID:password:verificationCodeHandler:completion:" \
    "fetchAppIDsWithTeamIdentifier:completion:" \
    "enableMemoryLimitWithAppIDIdentifier:completion:" \
    "signOut"; do
    if ! grep -Fxq "$selector" <<<"$bridge_strings"; then
        echo "AMEMemoryLimitBridge selector missing from built framework: $selector" >&2
        exit 1
    fi
done

echo "[Amethyst] sidesign bridge - end ($framework)"
