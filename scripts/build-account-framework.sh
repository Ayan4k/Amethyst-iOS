#!/bin/bash
set -euo pipefail

# Builds the Swift side of the in-app memory-limit support and embeds it in the app bundle.
# It is deliberately built outside the CMake app target, the same way the StikJIT helper is, so a
# problem here can never break the normal Objective-C build: the app loads the framework with
# dlopen and simply reports "not loaded" when it is missing.

mode="$1"
source_dir="$2"
work_dir="$3"
sdk_path="${4:-}"
configuration="${5:-Debug}"

name=AmethystAccount
framework="$work_dir/$name.framework"
app="$work_dir/AngelAuraAmethyst.app"

build_framework() {
    rm -rf "$framework"
    mkdir -p "$framework/Modules"
    sdk="${sdk_path:-$(xcrun --sdk iphoneos --show-sdk-path)}"
    xcrun --sdk iphoneos swiftc \
        -sdk "$sdk" \
        -target arm64-apple-ios14.0 \
        -swift-version 5 \
        -O \
        -module-name "$name" \
        -emit-library \
        -emit-module \
        -emit-module-path "$framework/Modules/$name.swiftmodule" \
        -install_name "@rpath/$name.framework/$name" \
        -o "$framework/$name" \
        "$source_dir/AccountKit/Sources/$name"/*.swift
    cat > "$framework/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>en</string>
	<key>CFBundleExecutable</key><string>$name</string>
	<key>CFBundleIdentifier</key><string>org.angelauramc.amethyst.account</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>$name</string>
	<key>CFBundlePackageType</key><string>FMWK</string>
	<key>CFBundleShortVersionString</key><string>1.0</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>MinimumOSVersion</key><string>14.0</string>
	<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
</dict>
</plist>
PLIST
    echo "[Amethyst] account framework built at $framework"
}

embed_framework() {
    if [ ! -d "$framework" ]; then
        echo "account framework missing: $framework" >&2
        exit 1
    fi
    mkdir -p "$app/Frameworks"
    rm -rf "$app/Frameworks/$name.framework"
    cp -R "$framework" "$app/Frameworks/"
    install_name_tool -id "@rpath/$name.framework/$name" "$app/Frameworks/$name.framework/$name"
    # the app is signed with ldid later and that step does not touch embedded frameworks
    if command -v ldid >/dev/null 2>&1; then
        ldid -S "$app/Frameworks/$name.framework/$name" || true
    fi
    echo "[Amethyst] account framework embedded in the app bundle"
}

case "$mode" in
    build) build_framework ;;
    embed) embed_framework ;;
    *) echo "usage: $0 build|embed source_dir work_dir [sdk_path] [configuration]" >&2; exit 1 ;;
esac
