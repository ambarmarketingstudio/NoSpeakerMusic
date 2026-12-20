#!/bin/sh
# Builds NoSpeaker Music.app (universal Apple Silicon + Intel, macOS 13+).
#
#   ./build_app.sh            build "./NoSpeaker Music.app"
#   ./build_app.sh install    also copy to "/Applications/NoSpeaker Music.app"
set -e
cd "$(dirname "$0")"

APP="NoSpeaker Music.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

mkdir -p "$MACOS" "$RESOURCES" build

cat << 'EOF' > "$CONTENTS/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>es</string>
    <key>CFBundleExecutable</key>
    <string>NoSpeakerMusic</string>
    <key>CFBundleIdentifier</key>
    <string>com.a90.nospeaker.music</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>NoSpeaker Music</string>
    <key>CFBundleDisplayName</key>
    <string>NoSpeaker Music</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAudioCaptureUsageDescription</key>
    <string>NoSpeaker Music escucha el audio de tus bocinas para sincronizar el motor háptico del trackpad en tiempo real.</string>
</dict>
</plist>
EOF

[ -f assets/AppIcon.icns ] && cp assets/AppIcon.icns "$RESOURCES/AppIcon.icns"

echo "building NoSpeaker Music.app (Apple Silicon)…"
swiftc -O -parse-as-library -target arm64-apple-macos13.0 NoSpeakerApp.swift -o build/NoSpeakerMusic-arm64

if swiftc -O -parse-as-library -target x86_64-apple-macos13.0 NoSpeakerApp.swift -o build/NoSpeakerMusic-x86_64 2>/dev/null; then
    echo "creating universal binary (arm64 + x86_64)…"
    lipo -create build/NoSpeakerMusic-arm64 build/NoSpeakerMusic-x86_64 -output "$MACOS/NoSpeakerMusic"
else
    mv -f build/NoSpeakerMusic-arm64 "$MACOS/NoSpeakerMusic"
fi

codesign -s - -f --deep "$APP" 2>/dev/null
echo "built ./$APP"

if [ "$1" = "install" ]; then
    ditto "$APP" "/Applications/$APP"
    touch "/Applications/$APP"
    echo "installed /Applications/$APP"
fi
