#!/bin/bash
# Builds build/Connection.app for this Mac. ARCHS="arm64 x86_64" makes it run on Apple silicon and Intel.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${CONFIG:-release} ARCHS=${ARCHS:-$(uname -m)}
APP=${APP:-build/Connection.app}; rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# Each architecture gets its own folder: in a shared one, the last build replaces the others.
build() { swift build -c $CONFIG --triple $1-apple-macosx14.0 --scratch-path "${SCRATCH:-.build}/$1" "${@:2}"; }
JOBS=() SLICES=()
for A in $ARCHS; do build $A --product Connection & JOBS+=($!); done
for J in "${JOBS[@]}"; do wait $J; done
for A in $ARCHS; do SLICES+=("$(build $A --show-bin-path)/Connection"); done
lipo -create "${SLICES[@]}" -output "$APP/Contents/MacOS/Connection"
strip -S -x "$APP/Contents/MacOS/Connection"   # debug information holds the paths of the Mac it was built on
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
swift scripts/icon.swift "$T/Connection.iconset"; iconutil -c icns "$T/Connection.iconset" -o "$APP/Contents/Resources/Connection.icns"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Connection</string>
<key>CFBundleDisplayName</key><string>Connection</string>
<key>CFBundleIdentifier</key><string>app.connection.mac</string>
<key>CFBundleExecutable</key><string>Connection</string>
<key>CFBundleIconFile</key><string>Connection</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.1</string>
<key>CFBundleVersion</key><string>2</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>Connection uses your local network to reach servers and other Macs you choose.</string>
<key>NSBonjourServices</key><array><string>_connection-mac._tcp</string><string>_connection-pair._tcp</string></array>
<key>NSFaceIDUsageDescription</key><string>Connection asks before signing the handover of an artifact.</string>
<!-- WebDAV and S3 servers may be http-only; the app asks before using one unencrypted. -->
<key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict>
<key>UTExportedTypeDeclarations</key><array><dict>
<key>UTTypeIdentifier</key><string>app.connection.item</string><key>UTTypeConformsTo</key><array><string>public.data</string></array>
</dict></array>
</dict></plist>
P
codesign --force --sign - "$APP"
codesign --verify --strict "$APP" && echo "Built $APP"
