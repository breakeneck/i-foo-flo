#!/bin/bash
# Build "FooFlo Desktop.app" from Sources/*.swift
set -euo pipefail
cd "$(dirname "$0")"

APP="FooFlo Desktop.app"
OLD_APP=FooBarSwift.app   # name before the rename; removed so only one tile exists
BIN=$APP/Contents/MacOS/FooBarSwift
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 \
    -framework AppKit -framework AVFoundation -framework MediaPlayer -framework Network -framework WebKit \
    -o "$BIN.tmp" $(ls Sources/*.swift | grep -v makeicon.swift)
mv "$BIN.tmp" "$BIN"

# icon from the Python app's glyph
GLYPH="$HOME/dev/foobar-qt/musical-note.png"
if [ -f "$GLYPH" ]; then
    swift Sources/makeicon.swift "$GLYPH" "$APP/Contents/Resources/AppIcon.icns" \
        || echo "warn: icon build failed, continuing"
fi

# server-side scan script: single source of truth, shared with the Android client
cp shared/scan.py "$APP/Contents/Resources/scan.py"
cp shared/notes.py "$APP/Contents/Resources/notes.py"   # AI notes reader/writer (notes.db on the server)
cp shared/cast_server.py "$APP/Contents/Resources/cast_server.py"   # file server for playing on speakers
cp shared/settings.py "$APP/Contents/Resources/settings.py"   # shared settings (Mac + phone) merge

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>FooFlo Desktop</string>
    <key>CFBundleDisplayName</key><string>FooFlo Desktop</string>
    <key>CFBundleIdentifier</key><string>com.breakeneck.foobar-swift</string>
    <key>CFBundleExecutable</key><string>FooBarSwift</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleVersion</key><string>0.2</string>
    <key>CFBundleShortVersionString</key><string>0.2</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSAppleMusicUsageDescription</key><string>FooFlo Desktop сканує вашу fonoteku для відтворення.</string>
    <key>NSLocalNetworkUsageDescription</key><string>FooFlo Desktop керує колонками через Home Assistant у вашій мережі.</string>
    <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
    <key>NSDownloadsFolderUsageDescription</key><string>FooFlo Desktop відкриває музику з теки Завантаження.</string>
</dict>
</plist>
EOF

codesign --force --sign 7B228DEF19A88C43B09524F85DA99C9AB55E16EC "$APP" 2>/dev/null \
  || codesign --force --sign - "$APP" 2>/dev/null || true
echo "built: $(pwd)/$APP"

# Install to ~/Applications — the ONE canonical instance. Unregister the
# repo build copy from LaunchServices so Launchpad/Dock never show a second tile.
INSTALL_DIR="$HOME/Applications"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister
mkdir -p "$INSTALL_DIR"
pkill -x FooBarSwift 2>/dev/null || true
rm -rf "$INSTALL_DIR/$APP" "$INSTALL_DIR/$OLD_APP" "$OLD_APP"
"$LSREGISTER" -u "$INSTALL_DIR/$OLD_APP" 2>/dev/null || true
cp -R "$APP" "$INSTALL_DIR/"
"$LSREGISTER" -u "$(pwd)/$APP" 2>/dev/null || true
"$LSREGISTER" -f "$INSTALL_DIR/$APP" 2>/dev/null || true
echo "installed: $INSTALL_DIR/$APP"
open "$INSTALL_DIR/$APP"
echo "launched."