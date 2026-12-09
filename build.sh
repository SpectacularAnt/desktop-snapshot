#!/bin/bash
# Builds and installs ~/Applications/Desktop Snapshot.app.
# Click it to restore a saved layout (Return) or save the current one.
set -euo pipefail
cd "$(dirname "$0")"
DEST="$HOME/Applications"
BUILD="$(mktemp -d)"
mkdir -p "$DEST"

icon() {  # icon <symbol> <top> <bottom> <out.icns>
  local set="$BUILD/$(basename "$4" .icns).iconset"; mkdir -p "$set"
  "$BUILD/make_icon" "$1" "$2" "$3" "$BUILD/base.png"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$BUILD/base.png" --out "$set/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$BUILD/base.png" --out "$set/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$set" -o "$4"
}

plist() {  # plist <dir> <name> <bundle id> <executable> <background-only 0|1>
  cat > "$1/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$2</string>
  <key>CFBundleDisplayName</key><string>$2</string>
  <key>CFBundleIdentifier</key><string>$3</string>
  <key>CFBundleExecutable</key><string>$4</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><$( [ "$5" = 1 ] && echo true || echo false )/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
}

swiftc -O make_icon.swift -o "$BUILD/make_icon" 2>/dev/null

# Engine
ENGINE="$DEST/Desktop Snapshot.app"
rm -rf "$ENGINE"; mkdir -p "$ENGINE/Contents/MacOS" "$ENGINE/Contents/Resources"
swiftc -O DesktopSnapshot.swift -o "$ENGINE/Contents/MacOS/DesktopSnapshot"
plist "$ENGINE" "Desktop Snapshot" "local.desktopsnapshot" "DesktopSnapshot" 0
icon "rectangle.3.group" 5B6CFF 3A3FBF "$ENGINE/Contents/Resources/AppIcon.icns"
codesign --force --sign - --identifier local.desktopsnapshot "$ENGINE"

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$ENGINE" 2>/dev/null || true
rm -rf "$BUILD"
echo "Installed to $DEST"
