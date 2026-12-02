#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="SMART Info"
BUNDLE_ID="com.local.smartinfo"
BUILD_DIR="$PROJECT_DIR/dist"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"

cd "$PROJECT_DIR"

export TMPDIR="$PROJECT_DIR/.build/tmp"
export CLANG_MODULE_CACHE_PATH="$PROJECT_DIR/.build/module-cache"
export SWIFT_MODULECACHE_PATH="$PROJECT_DIR/.build/module-cache"
mkdir -p "$TMPDIR" "$CLANG_MODULE_CACHE_PATH"

echo "==> 1. Building release binary..."
swift build --disable-sandbox -c release \
    --cache-path "$PROJECT_DIR/.build/spm-cache" \
    --config-path "$PROJECT_DIR/.build/spm-config" \
    --security-path "$PROJECT_DIR/.build/spm-security" \
    -Xcc -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
    -Xswiftc -module-cache-path -Xswiftc "$CLANG_MODULE_CACHE_PATH"

BIN_PATH="$(swift build --disable-sandbox -c release --show-bin-path \
    --cache-path "$PROJECT_DIR/.build/spm-cache" \
    --config-path "$PROJECT_DIR/.build/spm-config" \
    --security-path "$PROJECT_DIR/.build/spm-security")/SMARTInfo"
if [[ ! -f "$BIN_PATH" ]]; then
    echo "Error: Binary not found at $BIN_PATH"
    exit 1
fi

echo "==> 2. Generating AppIcon.icns..."
rm -rf "$APP_BUNDLE" "$ICONSET_DIR"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
swift -module-cache-path "$CLANG_MODULE_CACHE_PATH" "$PROJECT_DIR/scripts/generate_icon.swift" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

echo "==> 3. Assembling app bundle..."
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/SMARTInfo"
chmod +x "$APP_BUNDLE/Contents/MacOS/SMARTInfo"

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh-Hans</string>
    <key>CFBundleDisplayName</key>
    <string>SMART Info</string>
    <key>CFBundleExecutable</key>
    <string>SMARTInfo</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>SMART Info</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

printf "APPL????" > "$APP_BUNDLE/Contents/PkgInfo"

echo "==> 4. Stripping extended attributes and signing cleanly..."
xattr -cr "$APP_BUNDLE"
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

echo "==> Done! App bundle created at: $APP_BUNDLE"
