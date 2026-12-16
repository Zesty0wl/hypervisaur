#!/bin/zsh

# Builds a notarized installer package of Hypervisaur for distribution outside the Mac App Store, and an archive of the
# source of the QEMU that comes with it, to publish alongside the package.
#
# Usage: Scripts/release.sh <output directory>
#
# Requires Developer ID Application and Developer ID Installer certificates in the keychain, a Developer ID
# provisioning profile for the app's bundle identifier named by HYPERVISAUR_PROFILE (the app uses the USB accessory
# entitlement, which needs one), and credentials for notarization: either a notarytool keychain profile, or an App
# Store Connect API key.
#
#   HYPERVISAUR_PROFILE      name of the provisioning profile, such as "Hypervisaur Developer ID"
#   NOTARY_KEYCHAIN_PROFILE  name of a profile saved with `xcrun notarytool store-credentials`
#
# or, instead of a keychain profile:
#
#   ASC_KEY_PATH      path to the AuthKey_XXXXXXXXXX.p8 file
#   ASC_KEY_ID        the key's ID
#   ASC_ISSUER_ID     the key's issuer ID
#
# Optionally, when QEMU hasn't changed since the last release:
#
#   HYPERVISAUR_QEMU_SOURCES  path to the last release's archive of QEMU's sources, to use the QEMU that's in Build/QEMU
#                             already, which was built from them, rather than building it again

set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "Usage: $0 <output directory>" >&2
    exit 64
fi

NOTARY_KEYCHAIN_PROFILE="${NOTARY_KEYCHAIN_PROFILE:-}"
required=(HYPERVISAUR_PROFILE)
[[ -n "$NOTARY_KEYCHAIN_PROFILE" ]] || required+=(ASC_KEY_PATH ASC_KEY_ID ASC_ISSUER_ID)
for variable in "${required[@]}"; do
    if [[ -z "${(P)variable:-}" ]]; then
        echo "Set $variable before running this script." >&2
        exit 64
    fi
done

ROOT="${0:A:h:h}"
OUTPUT="${1:A}"
CONFIG="$ROOT/VirtualBuddy/Config"

setting() {
    sed -n "s/^$1 = //p" "$CONFIG/$2" | head -1
}

VERSION="$(setting MARKETING_VERSION Versions.xcconfig)"
TEAM_ID="$(setting VB_DEVELOPMENT_TEAM Security.xcconfig)"
BUNDLE_ID="$(setting VB_BUNDLE_ID_PREFIX Signing.xcconfig)hypervisaur"

ARCHIVE="$OUTPUT/Hypervisaur.xcarchive"
EXPORT="$OUTPUT/export"
APP="$EXPORT/Hypervisaur.app"
PACKAGE="$OUTPUT/Hypervisaur-$VERSION.pkg"
QEMU_SOURCES="$OUTPUT/Hypervisaur-$VERSION-QEMU-sources.tar"

notarize() {
    if [[ -n "$NOTARY_KEYCHAIN_PROFILE" ]]; then
        xcrun notarytool submit "$1" --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" --wait --timeout 30m
    else
        xcrun notarytool submit "$1" --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" --wait --timeout 30m
    fi
}

echo "Building Hypervisaur $VERSION for team $TEAM_ID"

rm -rf "$ARCHIVE" "$EXPORT" "$PACKAGE" "$QEMU_SOURCES"
mkdir -p "$OUTPUT"

# QEMU is built from source for each release, and the sources it was built from are kept for publishing with it.
# One that's been built already is only used if it's from the same sources, build script and patches as this release.
if [[ -n "${HYPERVISAUR_QEMU_SOURCES:-}" ]]; then
    echo "Using the QEMU that's been built already"
    PUBLISHED="$(mktemp -d)"
    tar -xf "$HYPERVISAUR_QEMU_SOURCES" -C "$PUBLISHED" build-qemu.sh QEMUPatches
    if ! cmp -s "$PUBLISHED/build-qemu.sh" "$ROOT/Scripts/build-qemu.sh" || ! diff -rq "$PUBLISHED/QEMUPatches" "$ROOT/Scripts/QEMUPatches" > /dev/null; then
        echo "QEMU's build script or patches have changed since ${HYPERVISAUR_QEMU_SOURCES:t}, so it has to be built again." >&2
        exit 65
    fi
    rm -rf "$PUBLISHED"
    # Versions.txt starts with a comment, then lists the name, version, URL and checksum of everything that was built.
    tail -n +2 "$ROOT/Build/QEMU/Contents/Resources/QEMU/Versions.txt" | while read -r package; do
        if ! grep -qF "\"$package\"" "$ROOT/Scripts/build-qemu.sh"; then
            echo "The QEMU in Build/QEMU was built from other sources: $package" >&2
            exit 65
        fi
    done
    cp "$HYPERVISAUR_QEMU_SOURCES" "$QEMU_SOURCES"
else
    "$ROOT/Scripts/build-qemu.sh" --sources-archive "$QEMU_SOURCES"
fi

xcodebuild -project "$ROOT/VirtualBuddy.xcodeproj" -scheme VirtualBuddy -configuration Release \
    -destination "generic/platform=macOS" -archivePath "$ARCHIVE" archive

EXPORT_OPTIONS="$OUTPUT/ExportOptions.plist"
cat > "$EXPORT_OPTIONS" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>Developer ID Application</string>
    <key>teamID</key>
    <string>$TEAM_ID</string>
    <key>provisioningProfiles</key>
    <dict>
        <key>$BUNDLE_ID</key>
        <string>$HYPERVISAUR_PROFILE</string>
    </dict>
</dict>
</plist>
EOF

xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT" -exportOptionsPlist "$EXPORT_OPTIONS"

# QEMU can only use the Hypervisor framework with its entitlement, and only load its libraries if they're signed by the same team.
QEMU="$APP/Contents/MacOS/qemu-system-aarch64"
codesign --verify --strict "$QEMU"
# codesign's output is kept before it's searched: with pipefail, grep -q stopping at the first match would make codesign,
# and so the check, fail with a broken pipe.
if [[ "$(codesign --display --entitlements - "$QEMU" 2> /dev/null)" != *com.apple.security.hypervisor* ]]; then
    echo "QEMU lost its Hypervisor framework entitlement when the app was exported." >&2
    exit 70
fi
for library in "$APP/Contents/Frameworks"/*.dylib; do
    if ! grep -qx "TeamIdentifier=$TEAM_ID" <<< "$(codesign --display --verbose=2 "$library" 2>&1)"; then
        echo "${library:t} isn't signed by team $TEAM_ID." >&2
        exit 70
    fi
done

echo "Notarizing the app"
APP_ZIP="$OUTPUT/Hypervisaur.zip"
ditto -c -k --keepParent "$APP" "$APP_ZIP"
notarize "$APP_ZIP"
rm "$APP_ZIP"
xcrun stapler staple "$APP"

echo "Creating the installer package"
PACKAGE_ROOT="$OUTPUT/package-root"
COMPONENT="$OUTPUT/Hypervisaur-component.pkg"
rm -rf "$PACKAGE_ROOT" "$COMPONENT"
mkdir -p "$PACKAGE_ROOT"
ditto "$APP" "$PACKAGE_ROOT/Hypervisaur.app"

# Installs where it's meant to, rather than over a copy of the app that the user moved somewhere else.
COMPONENT_PLIST="$OUTPUT/components.plist"
pkgbuild --analyze --root "$PACKAGE_ROOT" "$COMPONENT_PLIST"
plutil -replace 0.BundleIsRelocatable -bool NO "$COMPONENT_PLIST"

# The package's script lets administrators change the installed app, which is how the app updates itself.
pkgbuild --root "$PACKAGE_ROOT" --component-plist "$COMPONENT_PLIST" --install-location /Applications \
    --scripts "$ROOT/Scripts/Installer" \
    --identifier "$BUNDLE_ID.pkg" --version "$VERSION" "$COMPONENT"

DISTRIBUTION="$OUTPUT/distribution.xml"
cat > "$DISTRIBUTION" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Hypervisaur $VERSION</title>
    <options customize="never" require-scripts="false" hostArchitectures="arm64"/>
    <domains enable_localSystem="true"/>
    <volume-check>
        <allowed-os-versions>
            <os-version min="$(setting MACOSX_DEPLOYMENT_TARGET Versions.xcconfig)"/>
        </allowed-os-versions>
    </volume-check>
    <choices-outline>
        <line choice="default"/>
    </choices-outline>
    <choice id="default" title="Hypervisaur">
        <pkg-ref id="$BUNDLE_ID.pkg"/>
    </choice>
    <pkg-ref id="$BUNDLE_ID.pkg" version="$VERSION" onConclusion="none">${COMPONENT:t}</pkg-ref>
</installer-gui-script>
EOF

productbuild --distribution "$DISTRIBUTION" --package-path "$OUTPUT" --sign "Developer ID Installer" --timestamp "$PACKAGE"
rm -rf "$PACKAGE_ROOT" "$COMPONENT" "$COMPONENT_PLIST" "$DISTRIBUTION"

echo "Notarizing the installer package"
notarize "$PACKAGE"
xcrun stapler staple "$PACKAGE"

spctl --assess --type install --verbose "$PACKAGE"
spctl --assess --type execute --verbose "$APP"

echo "Created $PACKAGE"
echo "Publish $QEMU_SOURCES with it: it's the source of the QEMU in the app, which the GPL requires to be available."
