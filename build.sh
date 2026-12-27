#!/bin/bash
# Builds Sift.app next to this script.
# Set SIGN_IDENTITY to sign it for sharing (release.sh does this). Otherwise it's signed for this Mac only.
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release --product Sift
APP=Sift.app
VERSION=$(cat VERSION)
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Sift "$APP/Contents/MacOS/Sift"
[ -f AppIcon.icns ] && cp AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Sift</string>
<key>CFBundleDisplayName</key><string>Sift</string>
<key>CFBundleIdentifier</key><string>xyz.samyou.sift</string>
<key>CFBundleExecutable</key><string>Sift</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSRemovableVolumesUsageDescription</key><string>Sift copies photos from your memory cards and stores them on your external drive.</string>
<key>NSDesktopFolderUsageDescription</key><string>Sift needs this to use a folder you chose on your Desktop.</string>
<key>NSDocumentsFolderUsageDescription</key><string>Sift needs this to use a folder you chose in Documents.</string>
<key>NSDownloadsFolderUsageDescription</key><string>Sift needs this to use a folder you chose in Downloads.</string>
</dict></plist>
P
if [ -n "${SIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
else
  codesign --force --sign - "$APP"
fi
echo "Built $PWD/$APP"
