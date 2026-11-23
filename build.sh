#!/bin/zsh
# Compila Grabadora Mac.app y la copia a /Applications
set -e
cd "$(dirname "$0")"
APP="Grabadora Mac.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# MP3: LAME (brew install lame) enlazado estáticamente → la app no depende de Homebrew
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos15.0 \
  -import-objc-header bridge.h -I/opt/homebrew/include \
  -Xlinker /opt/homebrew/lib/libmp3lame.a -Xlinker /opt/homebrew/lib/libmpg123.a \
  -o "$APP/Contents/MacOS/GrabadoraMac" GrabadoraMac.swift
[ -f AppIcon.icns ] || { swift make_icon.swift AppIcon.iconset && iconutil -c icns AppIcon.iconset -o AppIcon.icns; }
cp AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Grabadora Mac</string>
  <key>CFBundleDisplayName</key><string>Grabadora Mac</string>
  <key>CFBundleIdentifier</key><string>local.grabadoramac</string>
  <key>CFBundleExecutable</key><string>GrabadoraMac</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSUIElement</key><true/>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSAudioCaptureUsageDescription</key><string>Necesario para grabar el audio que reproduce la Mac.</string>
</dict></plist>
EOF
codesign --force --deep --sign - "$APP"
mkdir -p /Applications
pkill -x GrabadoraMac 2>/dev/null || true
rm -rf /Applications/"$APP"
cp -R "$APP" /Applications/
echo "OK → /Applications/$APP"
