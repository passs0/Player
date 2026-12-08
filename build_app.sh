#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

APP_NAME="Player"
BUILD_DIR="$SCRIPT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
MODULE_CACHE="/tmp/swift-cache"

echo "🔨 Building $APP_NAME for macOS..."

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$MODULE_CACHE"

SDK_PATH="$(xcrun --show-sdk-path)"

# Collect all swift sources
SWIFT_FILES=()
while IFS= read -r file; do
    SWIFT_FILES+=("$file")
done < <(find Sources/Player -name "*.swift")

echo "📦 Compiling ${#SWIFT_FILES[@]} Swift source files..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
swiftc \
    -target arm64-apple-macos13.0 \
    -sdk "$SDK_PATH" \
    -module-cache-path "$MODULE_CACHE" \
    -Osize \
    -whole-module-optimization \
    -Xlinker -dead_strip \
    "${SWIFT_FILES[@]}" \
    -o "$MACOS_DIR/$APP_NAME"

# Clean compiler cache to keep system lean
rm -rf "$MODULE_CACHE"

# Strip unneeded local debug symbols and symbol tables before signing
strip -rSTx "$MACOS_DIR/$APP_NAME"

echo "📄 Copying Info.plist and AppIcon.icns..."
cp "Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
if [ -d "assets/Player.icon" ]; then
    if xcrun --find actool >/dev/null 2>&1; then
        echo "🎨 Compiling the Light, Dark, Clear, and Tinted app icon variants..."
        PARTIAL_PLIST="$(mktemp "$BUILD_DIR/icon-partial.XXXXXX")"
        xcrun actool "assets/Player.icon" \
            --compile "$RESOURCES_DIR" \
            --platform macosx \
            --minimum-deployment-target 13.0 \
            --app-icon Player \
            --compress-pngs \
            --enable-on-demand-resources NO \
            --development-region en \
            --target-device mac \
            --output-partial-info-plist "$PARTIAL_PLIST" \
            --output-format human-readable-text
        /usr/libexec/PlistBuddy -c "Delete :CFBundleIconFile" "$CONTENTS_DIR/Info.plist" 2>/dev/null || true
        /usr/libexec/PlistBuddy -c "Delete :CFBundleIconName" "$CONTENTS_DIR/Info.plist" 2>/dev/null || true
        /usr/libexec/PlistBuddy -c "Merge \"$PARTIAL_PLIST\"" "$CONTENTS_DIR/Info.plist"
        rm -f "$PARTIAL_PLIST"
        if [ -f "$RESOURCES_DIR/Assets.car" ]; then
            cp "$RESOURCES_DIR/Assets.car" "Resources/Assets.car"
        fi
    elif [ -f "Resources/Assets.car" ]; then
        echo "🎨 Using precompiled dynamic Assets.car (Light, Dark, Clear, and Tinted variants)..."
        cp "Resources/Assets.car" "$RESOURCES_DIR/Assets.car"
        if [ -f "Resources/Player.icns" ]; then
            cp "Resources/Player.icns" "$RESOURCES_DIR/Player.icns"
        fi
        /usr/libexec/PlistBuddy -c "Set :CFBundleIconName Player" "$CONTENTS_DIR/Info.plist" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :CFBundleIconName string Player" "$CONTENTS_DIR/Info.plist"
        /usr/libexec/PlistBuddy -c "Set :CFBundleIconFile Player" "$CONTENTS_DIR/Info.plist" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string Player" "$CONTENTS_DIR/Info.plist"
    elif [ "${CI:-}" = "true" ]; then
        echo "Error: Xcode with actool is required to build the dynamic app icon." >&2
        exit 1
    else
        echo "Warning: actool is unavailable; using the legacy static icon for this local build." >&2
    fi
fi

# Assets.car carries the four appearance variants; keep the legacy ICNS only when Assets.car is absent.
if [ ! -f "$RESOURCES_DIR/Assets.car" ] && [ ! -f "$RESOURCES_DIR/Player.icns" ] && [ -f "Resources/AppIcon.icns" ]; then
    cp "Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi

# Clear quarantine and extended attributes
xattr -cr "$APP_BUNDLE" 2>/dev/null || true

echo "🔐 Ad-hoc code signing $APP_NAME.app..."
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "✅ Successfully built $APP_BUNDLE"
ls -ld "$APP_BUNDLE"

if [ -z "${CI:-}" ]; then
    echo "🚀 Installing cleanly to /Applications/$APP_NAME.app..."
    rm -rf "/Applications/$APP_NAME.app"
    cp -R "$APP_BUNDLE" "/Applications/$APP_NAME.app"

    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/$APP_NAME.app" 2>/dev/null || true
    echo "✨ Installed to /Applications/$APP_NAME.app"
fi
