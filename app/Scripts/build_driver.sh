#!/bin/sh
# Builds dist/UR44Virtual.driver (ad-hoc signed; Scripts/build.sh --release re-signs it with Developer ID) (Core Audio server plug-in with the "UR44 Stream Mix" / "UR44 Chat Mix" loopback devices)
# and runs its self-test first. Does not install anything.
set -e
cd "$(dirname "$0")/.."
VERSION="$(tr -d '[:space:]' < ../VERSION)"
BUILD="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
mkdir -p .build dist
clang -arch arm64 -O1 -g -fsanitize=address,undefined -framework CoreAudio -framework CoreFoundation -o .build/drivertest Driver/drivertest.c
.build/drivertest
D="dist/UR44Virtual.driver"
rm -rf "$D"; mkdir -p "$D/Contents/MacOS"
clang -arch arm64 -mmacosx-version-min=15.0 -bundle -O2 -fvisibility=hidden -Wall -Wextra -framework CoreAudio -framework CoreFoundation -o "$D/Contents/MacOS/UR44Virtual" Driver/UR44Virtual.c
cat > "$D/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleExecutable</key><string>UR44Virtual</string>
<key>CFBundleIdentifier</key><string>de.sakros.EasyMacDSP.UR44Virtual</string>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleName</key><string>UR44Virtual</string>
<key>CFBundlePackageType</key><string>BNDL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>CFPlugInFactories</key><dict><key>6F1A2C54-9B0E-4E7D-A1C3-55D2E8B7F044</key><string>UR44Virtual_Create</string></dict>
<key>CFPlugInTypes</key><dict><key>443ABAB8-E7B3-491A-B985-BEB9187030DB</key><array><string>6F1A2C54-9B0E-4E7D-A1C3-55D2E8B7F044</string></array></dict>
</dict></plist>
PLIST
codesign --force -s - "$D"
echo "built $D"
