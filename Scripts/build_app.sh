#!/bin/zsh
# Builds TokenBar.app and tokenbar-cli via SwiftPM against the active macOS SDK
# (e.g. macOS 27.0) so macOS enables native Liquid Glass window chrome and controls.
# Pass --with-widget to also include the desktop widget extension.
#
# Uses the Command Line Tools SDK directly; no Xcode project is required.
# Produces:
#   dist/TokenBar.app     double-clickable production app bundle (no test/dev code)
#   dist/tokenbar-cli     developer CLI (`--verify`, `--render`, `--dump-json`)
#   dist/tokenbar         symlink to tokenbar-cli for backward-compatible scripts

set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
DIST="$ROOT/dist"
APP="$DIST/TokenBar.app"
WIDGET="$APP/Contents/PlugIns/TokenBarWidget.appex"
SDK_PATH="$(xcrun --show-sdk-path)"
SDK_VER="$(xcrun --show-sdk-version)"
ARCH="$(uname -m)"

echo "==> Checking bundled remote_collect.py is up to date"
python3 "$ROOT/Scripts/bundle_remote.py" --check

echo "==> Building release targets via SwiftPM (SDK $SDK_VER, target ${ARCH}-apple-macos14.0)"
swift build -c release \
    -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$SDK_VER"

BIN_DIR="$(swift build -c release --show-bin-path)"
APP_BIN="$BIN_DIR/TokenBar"
CLI_BIN="$BIN_DIR/tokenbar-cli"

mkdir -p "$DIST"
cp "$CLI_BIN" "$DIST/tokenbar-cli"
ln -sf "tokenbar-cli" "$DIST/tokenbar"

echo "==> Assembling app bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$APP_BIN" "$APP/Contents/MacOS/TokenBar"
cp "$ROOT/Sources/TokenBarCore/Resources/remote_collect.py" "$APP/Contents/Resources/"
cp "$ROOT/Sources/TokenBarCore/Resources/model_prices.json" "$APP/Contents/Resources/"

if [[ "${1-}" == "--with-widget" ]]; then
    echo "==> Building desktop widget extension"
    mkdir -p "$WIDGET/Contents/MacOS"
    xcrun --sdk macosx swiftc -O -parse-as-library -application-extension \
        -sdk "$SDK_PATH" \
        -target "${ARCH}-apple-macos14.0" \
        -Xlinker -e -Xlinker _NSExtensionMain \
        Sources/TokenBarCore/Models/{UsageRecord,DateHelpers,WidgetUsageSnapshot}.swift \
        Sources/TokenBarCore/Aggregation/Formatting.swift \
        Sources/TokenBarSharedUI/{Theme,UsageTrendPlot}.swift \
        Sources/TokenBarWidget/TokenBarDesktopWidget.swift \
        -o "$WIDGET/Contents/MacOS/TokenBarWidget"
    cp Scripts/Widget-Info.plist "$WIDGET/Contents/Info.plist"
    codesign --force --sign - --entitlements Scripts/Widget.entitlements "$WIDGET"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>TokenBar</string>
    <key>CFBundleDisplayName</key>
    <string>TokenBar</string>
    <key>CFBundleIdentifier</key>
    <string>local.tokenbar</string>
    <key>CFBundleExecutable</key>
    <string>TokenBar</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>9</string>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>local.tokenbar.usage</string>
            <key>CFBundleURLSchemes</key>
            <array><string>tokenbar</string></array>
        </dict>
    </array>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <!-- Accessory app: menu bar only, no Dock icon, no app switcher entry. -->
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
PLIST

# Sign the host after signing any nested extension.
codesign --force --sign - "$APP"

echo "==> Done"
echo "    app:  $APP"
echo "    cli:  $DIST/tokenbar-cli"
echo
echo "Launch with:  open '$APP'"
echo "Verify with:  '$DIST/tokenbar-cli' --verify"
