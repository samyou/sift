#!/bin/bash
# Makes dist/Sift-<version>.dmg, signed and notarized so other people can install it.
#
# Needs a "Developer ID Application" certificate in the keychain, and Apple login details
# saved once with:  xcrun notarytool store-credentials sift-notary
#
#   ./release.sh              build, sign, notarize
#   ./release.sh --no-notary  build and sign only, to check the package
set -euo pipefail
cd "$(dirname "$0")"
PROFILE=${NOTARY_PROFILE:-sift-notary}
export SIGN_IDENTITY=${SIGN_IDENTITY:-Developer ID Application}
VERSION=$(cat VERSION)
DMG=dist/Sift-$VERSION.dmg
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

notarize() {
  # Prints Apple's own log if the check fails, since "Invalid" alone says nothing.
  local out id
  out=$(xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait 2>&1 | tee /dev/stderr) || true
  if ! grep -q "status: Accepted" <<<"$out"; then
    id=$(awk '/^ *id:/{print $2; exit}' <<<"$out")
    [ -n "$id" ] && xcrun notarytool log "$id" --keychain-profile "$PROFILE"
    echo "Notarization failed" >&2
    exit 1
  fi
}

./build.sh
codesign --verify --strict --deep Sift.app
mkdir -p dist
rm -f "$DMG"

if [ "${1:-}" != "--no-notary" ]; then
  # The app gets its own ticket, so it opens even if the Mac is offline.
  ditto -c -k --keepParent Sift.app "$STAGE/Sift.zip"
  notarize "$STAGE/Sift.zip"
  xcrun stapler staple Sift.app
fi

mkdir "$STAGE/dmg"
ditto Sift.app "$STAGE/dmg/Sift.app"
ln -s /Applications "$STAGE/dmg/Applications"
hdiutil create -quiet -volname Sift -srcfolder "$STAGE/dmg" -fs HFS+ -format UDZO "$DMG"
codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"

if [ "${1:-}" != "--no-notary" ]; then
  notarize "$DMG"
  xcrun stapler staple "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose "$DMG"
  spctl --assess --type execute --verbose Sift.app
fi
echo "Made $PWD/$DMG"
