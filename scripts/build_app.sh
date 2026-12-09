#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="SMART Info"
BUNDLE_ID="com.local.smartinfo"
BUILD_DIR="$PROJECT_DIR/dist"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"

UNIVERSAL=false
MAKE_DMG=false
MAKE_ZIP=false
VERSION="${APP_VERSION:-1.0.0}"
BUILD_NUMBER="${APP_BUILD_NUMBER:-1}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --universal)
            UNIVERSAL=true
            shift
            ;;
        --dmg)
            MAKE_DMG=true
            shift
            ;;
        --zip)
            MAKE_ZIP=true
            shift
            ;;
        --version)
            VERSION="${2#v}"
            shift 2
            ;;
        --build-number)
            BUILD_NUMBER="$2"
            shift 2
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

cd "$PROJECT_DIR"

export TMPDIR="$PROJECT_DIR/.build/tmp"
export CLANG_MODULE_CACHE_PATH="$PROJECT_DIR/.build/module-cache"
export SWIFT_MODULECACHE_PATH="$PROJECT_DIR/.build/module-cache"
mkdir -p "$TMPDIR" "$CLANG_MODULE_CACHE_PATH" "$BUILD_DIR"

SPM_COMMON_ARGS=(
    --disable-sandbox
    -c release
    --cache-path "$PROJECT_DIR/.build/spm-cache"
    --config-path "$PROJECT_DIR/.build/spm-config"
    --security-path "$PROJECT_DIR/.build/spm-security"
    -Xcc -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH"
    -Xswiftc -module-cache-path -Xswiftc "$CLANG_MODULE_CACHE_PATH"
)

echo "==> 1. Building release binary (version=$VERSION, universal=$UNIVERSAL)..."
FINAL_BIN="$BUILD_DIR/SMARTInfo-bin"
rm -f "$FINAL_BIN"

if [[ "$UNIVERSAL" == true ]]; then
    echo "    -> Building arm64..."
    swift build "${SPM_COMMON_ARGS[@]}" --scratch-path "$PROJECT_DIR/.build/arm64" --arch arm64
    ARM64_BIN="$(swift build --disable-sandbox -c release --scratch-path "$PROJECT_DIR/.build/arm64" --arch arm64 --show-bin-path \
        --cache-path "$PROJECT_DIR/.build/spm-cache" \
        --config-path "$PROJECT_DIR/.build/spm-config" \
        --security-path "$PROJECT_DIR/.build/spm-security")/SMARTInfo"
    cp "$ARM64_BIN" "$BUILD_DIR/SMARTInfo-arm64"

    echo "    -> Building x86_64..."
    swift build "${SPM_COMMON_ARGS[@]}" --scratch-path "$PROJECT_DIR/.build/x86_64" --arch x86_64
    X64_BIN="$(swift build --disable-sandbox -c release --scratch-path "$PROJECT_DIR/.build/x86_64" --arch x86_64 --show-bin-path \
        --cache-path "$PROJECT_DIR/.build/spm-cache" \
        --config-path "$PROJECT_DIR/.build/spm-config" \
        --security-path "$PROJECT_DIR/.build/spm-security")/SMARTInfo"
    cp "$X64_BIN" "$BUILD_DIR/SMARTInfo-x86_64"

    echo "    -> Creating universal binary via lipo..."
    lipo -create "$BUILD_DIR/SMARTInfo-arm64" "$BUILD_DIR/SMARTInfo-x86_64" -output "$FINAL_BIN"
    rm -f "$BUILD_DIR/SMARTInfo-arm64" "$BUILD_DIR/SMARTInfo-x86_64"
    lipo -info "$FINAL_BIN"
else
    swift build "${SPM_COMMON_ARGS[@]}"
    HOST_BIN="$(swift build --disable-sandbox -c release --show-bin-path \
        --cache-path "$PROJECT_DIR/.build/spm-cache" \
        --config-path "$PROJECT_DIR/.build/spm-config" \
        --security-path "$PROJECT_DIR/.build/spm-security")/SMARTInfo"
    cp "$HOST_BIN" "$FINAL_BIN"
fi

if [[ ! -f "$FINAL_BIN" ]]; then
    echo "Error: Binary not found at $FINAL_BIN"
    exit 1
fi

echo "==> 2. Generating AppIcon.icns..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
swift -module-cache-path "$CLANG_MODULE_CACHE_PATH" "$PROJECT_DIR/scripts/generate_icon.swift" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

echo "==> 3. Assembling app bundle..."
mv "$FINAL_BIN" "$APP_BUNDLE/Contents/MacOS/SMARTInfo"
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
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSRemovableVolumesUsageDescription</key>
    <string>SMART Info 需要访问外置 USB 移动存储设备接口，以通过 USB 直通读取硬盘的 S.M.A.R.T. 健康信息。</string>
</dict>
</plist>
EOF

printf "APPL????" > "$APP_BUNDLE/Contents/PkgInfo"

echo "==> 4. Stripping extended attributes and signing cleanly..."
xattr -cr "$APP_BUNDLE"
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

ARCH_TAG="universal"
if [[ "$UNIVERSAL" != true ]]; then
    ARCH_TAG="$(uname -m)"
fi

if [[ "$MAKE_ZIP" == true ]]; then
    ZIP_PATH="$BUILD_DIR/SMART-Info-${VERSION}-macos-${ARCH_TAG}.zip"
    echo "==> 5. Creating ZIP archive: $ZIP_PATH"
    rm -f "$ZIP_PATH"
    ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"
fi

if [[ "$MAKE_DMG" == true ]]; then
    DMG_PATH="$BUILD_DIR/SMART-Info-${VERSION}-macos-${ARCH_TAG}.dmg"
    DMG_STAGING="$BUILD_DIR/dmg-staging"
    echo "==> 6. Creating DMG image: $DMG_PATH"
    rm -rf "$DMG_STAGING" "$DMG_PATH"
    mkdir -p "$DMG_STAGING"
    cp -R "$APP_BUNDLE" "$DMG_STAGING/"
    ln -s /Applications "$DMG_STAGING/Applications"
    hdiutil create \
        -volname "$APP_NAME $VERSION" \
        -srcfolder "$DMG_STAGING" \
        -ov \
        -format UDZO \
        -imagekey zlib-level=9 \
        "$DMG_PATH"
    rm -rf "$DMG_STAGING"
fi

echo "==> Done! App bundle created at: $APP_BUNDLE"
