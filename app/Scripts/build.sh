#!/bin/bash
# Builds dist/EasyMacDSP.app (arm64) with the UR44Virtual plug-in inside it, and optionally the installer.
#
#   Scripts/build.sh                 development build, ad-hoc signed
#   Scripts/build.sh --pkg           also dist/EasyMacDSP-<version>.pkg, unsigned (for local install tests)
#   Scripts/build.sh --release       Developer ID signed app + plug-in (hardened runtime, timestamp), signed .pkg,
#                                    update zip, notarization when credentials exist, appcast
#   Scripts/build.sh --release --require-notarization   (CI) a missing notarization is an error
#
# Version: ../VERSION is the single source (CFBundleShortVersionString); CFBundleVersion is the commit count.
# Release settings come from the environment:
#   EASY_SIGN_IDENTITY       default "Developer ID Application: Philipp Schlosser (J82ZL7RLSF)"
#   EASY_INSTALLER_IDENTITY  default "Developer ID Installer: Philipp Schloesser (J82ZL7RLSF)"
#   EASY_NOTARY_PROFILE      a `notarytool store-credentials` keychain profile (local), or
#   NOTARY_KEY_PATH + NOTARY_KEY_ID + NOTARY_ISSUER   an App Store Connect API key (CI)
#   SPARKLE_PUBLIC_KEY       EdDSA public key; otherwise app/sparkle_public_key.txt
#   SPARKLE_PRIVATE_KEY_FILE EdDSA private key file for the appcast (CI); without it generate_appcast uses the
#                            key in the login keychain. Never commit a private key.
#   SPARKLE_FEED_URL         default https://github.com/S4kr0s/EasyMacDSP/releases/latest/download/appcast.xml
# Nothing on this Mac is installed or changed.
set -euo pipefail
cd "$(dirname "$0")/.."
APPDIR="$PWD"

RELEASE=0; PKG=0; REQUIRE_NOTARY=0
for arg in "$@"; do
    case "$arg" in
        --release) RELEASE=1; PKG=1 ;;
        --pkg) PKG=1 ;;
        --require-notarization) REQUIRE_NOTARY=1 ;;
        *) echo "usage: $0 [--pkg] [--release [--require-notarization]]" >&2; exit 2 ;;
    esac
done
fail() { echo "error: $*" >&2; exit 1; }
if [ "$REQUIRE_NOTARY" = 1 ] && [ "$RELEASE" = 0 ]; then fail "--require-notarization needs --release (a --pkg build is unsigned)."; fi

VERSION="$(tr -d '[:space:]' < ../VERSION)"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "../VERSION must hold a version like 1.0.0, found '$VERSION'"
BUILD="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
MIN_MACOS="15.0"
SIGN_ID="${EASY_SIGN_IDENTITY:-Developer ID Application: Philipp Schlosser (J82ZL7RLSF)}"
INSTALLER_ID="${EASY_INSTALLER_IDENTITY:-Developer ID Installer: Philipp Schloesser (J82ZL7RLSF)}"
FEED_URL="${SPARKLE_FEED_URL:-https://github.com/S4kr0s/EasyMacDSP/releases/latest/download/appcast.xml}"

# An identity is used only when it matches by its full name: never the first match.
has_identity() { security find-identity -v ${2:+-p "$2"} | grep -qF "\"$1\""; }
if [ "$RELEASE" = 1 ]; then
    has_identity "$SIGN_ID" codesigning || fail "signing identity \"$SIGN_ID\" not found in the keychain (set EASY_SIGN_IDENTITY)."
    has_identity "$INSTALLER_ID" || fail "installer identity \"$INSTALLER_ID\" not found. The .pkg needs a \"Developer ID Installer\" certificate: create it at developer.apple.com > Certificates, install it, or set EASY_INSTALLER_IDENTITY."
    SPARKLE_KEY="${SPARKLE_PUBLIC_KEY:-$( [ -f sparkle_public_key.txt ] && tr -d '[:space:]' < sparkle_public_key.txt || true)}"
    [ -n "$SPARKLE_KEY" ] || fail "no Sparkle public key: set SPARKLE_PUBLIC_KEY or commit app/sparkle_public_key.txt (the public half only)."
    [[ "$FEED_URL" =~ ^https://[A-Za-z0-9.-]+\.[A-Za-z]{2,}(:[0-9]+)?/[^[:space:]]+$ ]] \
        || fail "SPARKLE_FEED_URL must be an https URL with a host and a path (got \"$FEED_URL\")."
fi

[ -d /Applications/Xcode.app ] && export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build -c release --arch arm64 --product EasyMacDSP
BIN="$(swift build -c release --arch arm64 --show-bin-path)"
Scripts/build_driver.sh

APP="dist/EasyMacDSP.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN/EasyMacDSP" "$APP/Contents/MacOS/EasyMacDSP"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R Resources/en.lproj Resources/de.lproj "$APP/Contents/Resources/"
cp ../THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/THIRD_PARTY_NOTICES.md"
cp ../LICENSE "$APP/Contents/Resources/LICENSE"   # GPL-3.0 travels with the app, also in the update zip
# SwiftPM resource bundles of dependencies (EasyKit's strings and assets).
for b in "$BIN"/*.bundle; do [ -e "$b" ] && cp -R "$b" "$APP/Contents/Resources/"; done
cp -R dist/UR44Virtual.driver "$APP/Contents/Resources/UR44Virtual.driver"
sed -e "s/@VERSION@/$VERSION/g" -e "s/@BUILD@/$BUILD/g" -e "s/@MIN_MACOS@/$MIN_MACOS/g" Resources/Info.plist.in > "$APP/Contents/Info.plist"
if [ "$RELEASE" = 1 ]; then
    plutil -insert SUPublicEDKey -string "$SPARKLE_KEY" "$APP/Contents/Info.plist"
    plutil -insert SUFeedURL -string "$FEED_URL" "$APP/Contents/Info.plist"
fi
plutil -lint -s "$APP/Contents/Info.plist"

# Sparkle.framework from the SwiftPM build goes into Contents/Frameworks, signed inside out by EasyKit's script
# (ad hoc for development builds). The app is signed last, without --deep.
EMBED_SPARKLE=.build/checkouts/EasyKit/Scripts/embed-sparkle.sh
if [ "$RELEASE" = 1 ]; then
    "$EMBED_SPARKLE" "$APP" --sign "$SIGN_ID" --timestamp --framework "$BIN/Sparkle.framework"
else
    "$EMBED_SPARKLE" "$APP" --sign - --framework "$BIN/Sparkle.framework"
fi

DRIVER_IN_APP="$APP/Contents/Resources/UR44Virtual.driver"
if [ "$RELEASE" = 1 ]; then
    sign() { codesign --force --options runtime --timestamp -s "$SIGN_ID" "$@"; }
    sign "$DRIVER_IN_APP"
    sign "dist/UR44Virtual.driver"
    sign --entitlements EasyMacDSP.entitlements "$APP"
else
    codesign --force -s - "$DRIVER_IN_APP"
    codesign --force -s - --entitlements EasyMacDSP.entitlements "$APP"
fi
codesign --verify --deep --strict "$APP"
codesign --verify --strict dist/UR44Virtual.driver
echo "built $APP ($VERSION, build $BUILD)"
[ "$PKG" = 1 ] || exit 0

# --- notarization helper ---------------------------------------------------------------------
notary_args=()
if [ -n "${EASY_NOTARY_PROFILE:-}" ]; then
    notary_args=(--keychain-profile "$EASY_NOTARY_PROFILE")
elif [ -n "${NOTARY_KEY_PATH:-}" ] && [ -n "${NOTARY_KEY_ID:-}" ] && [ -n "${NOTARY_ISSUER:-}" ]; then
    notary_args=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
fi
NOTARIZED=0
notarize() {  # $1 file to submit, then the items to staple
    local file="$1"; shift
    xcrun notarytool submit "$file" ${notary_args[@]+"${notary_args[@]}"} --wait --timeout 30m | tee dist/notary.log
    grep -q "status: Accepted" dist/notary.log || fail "notarization of $file was not accepted (see dist/notary.log)"
    for item in "$@"; do xcrun stapler staple "$item"; xcrun stapler validate "$item"; done
}
can_notarize=0
if [ "$RELEASE" = 1 ] && [ ${#notary_args[@]} -gt 0 ]; then can_notarize=1; fi
if [ "$RELEASE" = 1 ] && [ "$can_notarize" = 0 ]; then
    [ "$REQUIRE_NOTARY" = 1 ] && fail "--require-notarization: no notary credentials (EASY_NOTARY_PROFILE or NOTARY_KEY_PATH/NOTARY_KEY_ID/NOTARY_ISSUER)."
    echo "warning: notarization skipped: no notary credentials. The build is signed but not notarized." >&2
fi

# The update zip holds the app only (Sparkle updates never touch the plug-in; the app manages it).
ZIP="dist/EasyMacDSP-$VERSION.zip"
rm -f "$ZIP"
if [ "$can_notarize" = 1 ]; then
    ditto -c -k --keepParent "$APP" "dist/notarize-app.zip"
    notarize "dist/notarize-app.zip" "$APP"
    rm -f "dist/notarize-app.zip"
fi
[ "$RELEASE" = 1 ] && ditto -c -k --keepParent "$APP" "$ZIP"

# --- installer: app (required) + virtual devices (optional) -----------------------------------
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/app-root/Applications" "$WORK/driver-root/Library/Audio/Plug-Ins/HAL" "$WORK/pkgs"
ditto "$APP" "$WORK/app-root/Applications/EasyMacDSP.app"
ditto dist/UR44Virtual.driver "$WORK/driver-root/Library/Audio/Plug-Ins/HAL/UR44Virtual.driver"
for root in app-root driver-root; do
    pkgbuild --analyze --root "$WORK/$root" "$WORK/$root.plist" >/dev/null
    # Install exactly where stated (never "update" a copy found elsewhere on the disk), and replace an app there
    # whatever its bundle ID (the com.s4kr0s.EasyMacDSP build had the same path).
    i=0; while plutil -extract "$i" xml1 -o - "$WORK/$root.plist" >/dev/null 2>&1; do
        plutil -replace "$i.BundleIsRelocatable" -bool NO "$WORK/$root.plist"
        plutil -replace "$i.BundleHasStrictIdentifier" -bool NO "$WORK/$root.plist"; i=$((i+1)); done
done
pkgbuild --root "$WORK/app-root" --component-plist "$WORK/app-root.plist" --install-location / \
    --identifier de.sakros.EasyMacDSP.app --version "$VERSION" "$WORK/pkgs/EasyMacDSP-app.pkg"
pkgutil --expand "$WORK/pkgs/EasyMacDSP-app.pkg" "$WORK/app-check"
if sed -n '/<strict-identifier>/,/<\/strict-identifier>/p' "$WORK/app-check/PackageInfo" | grep -q 'id="de.sakros.EasyMacDSP"'; then
    echo "error: the app package must not require a matching bundle ID at /Applications/EasyMacDSP.app" >&2; exit 1
fi
pkgbuild --root "$WORK/driver-root" --component-plist "$WORK/driver-root.plist" --install-location / \
    --scripts Installer/driver-scripts --identifier de.sakros.EasyMacDSP.UR44Virtual --version "$VERSION" \
    "$WORK/pkgs/EasyMacDSP-virtual-devices.pkg"
sed -e "s/@VERSION@/$VERSION/g" -e "s/@MIN_MACOS@/$MIN_MACOS/g" Installer/distribution.xml > "$WORK/distribution.xml"
PKGFILE="dist/EasyMacDSP-$VERSION.pkg"
rm -f "$PKGFILE"
sign_args=()
[ "$RELEASE" = 1 ] && sign_args=(--sign "$INSTALLER_ID" --timestamp)
cp -R Installer/Resources "$WORK/res"; cp ../LICENSE "$WORK/res/LICENSE.txt"
productbuild --distribution "$WORK/distribution.xml" --package-path "$WORK/pkgs" --resources "$WORK/res" \
    ${sign_args[@]+"${sign_args[@]}"} "$PKGFILE"
if [ "$RELEASE" = 1 ]; then
    pkgutil --check-signature "$PKGFILE"
    if [ "$can_notarize" = 1 ]; then
        notarize "$PKGFILE" "$PKGFILE"; NOTARIZED=1
        spctl -a -vv -t install "$PKGFILE"
        spctl -a -vv -t exec "$APP"
    else
        # Gatekeeper's verdict on every release build; without notarization it is expected to reject.
        spctl -a -vv -t exec "$APP" ||
            echo "warning: not notarized: Gatekeeper rejects $APP (see above), so do not publish this build." >&2
    fi
fi
echo "built $PKGFILE"
[ "$RELEASE" = 1 ] || exit 0

# --- appcast: generate_appcast on a folder holding only the update zip -----------------------
SPARKLE_BIN=.build/artifacts/sparkle/Sparkle/bin
mkdir -p "$WORK/appcast"; cp "$ZIP" "$WORK/appcast/"
key_args=()
[ -n "${SPARKLE_PRIVATE_KEY_FILE:-}" ] && key_args=(--ed-key-file "$SPARKLE_PRIVATE_KEY_FILE")
"$SPARKLE_BIN/generate_appcast" ${key_args[@]+"${key_args[@]}"} \
    --download-url-prefix "https://github.com/S4kr0s/EasyMacDSP/releases/download/v$VERSION/" \
    --link "https://github.com/S4kr0s/EasyMacDSP" -o dist/appcast.xml "$WORK/appcast" 2>&1 | tee "$WORK/appcast.log" \
    || fail "generate_appcast failed: no Sparkle private key (SPARKLE_PRIVATE_KEY_FILE or the login keychain)."
# generate_appcast only warns when the private key does not belong to the app's SUPublicEDKey; such a feed
# would make every update fail, so stop here.
! grep -q "does not match" "$WORK/appcast.log" || { rm -f dist/appcast.xml; fail "the Sparkle private key does not match SUPublicEDKey."; }
grep -q 'sparkle:edSignature=' dist/appcast.xml || fail "dist/appcast.xml has no EdDSA signature."
echo "built dist/appcast.xml"
[ "$NOTARIZED" = 1 ] || echo "note: $PKGFILE and $ZIP are signed but NOT notarized." >&2
echo "release files: $PKGFILE $ZIP dist/appcast.xml"
