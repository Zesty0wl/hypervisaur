#!/bin/zsh

# Copies the QEMU that Scripts/build-qemu.sh built into Hypervisaur.app, and signs it with the app's identity. Run by
# the app target's "Embed QEMU" build phase, before Xcode signs the app itself.

set -euo pipefail

SOURCE="$SRCROOT/Build/QEMU/Contents"
DESTINATION="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
ENTITLEMENTS="$SRCROOT/VirtualBuddy/Config/Entitlements/QEMU.entitlements"

if [[ ! -x "$SOURCE/MacOS/qemu-system-aarch64" ]]; then
    echo "error: QEMU hasn't been built. Run Scripts/build-qemu.sh, which takes a few minutes, then build again."
    exit 1
fi

ditto "$SOURCE" "$DESTINATION"

if [[ "${CODE_SIGNING_ALLOWED:-YES}" == NO ]]; then
    exit 0
fi

# Archives are notarized, which needs a secure timestamp. Other builds skip it, so that they don't need the network.
if [[ "$ACTION" == install ]]; then
    TIMESTAMP=--timestamp
else
    TIMESTAMP=--timestamp=none
fi

sign() {
    codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --options runtime "$TIMESTAMP" "$@"
}

# The libraries first, since QEMU's signature doesn't cover them but library validation checks that they're signed by
# the same team.
for library in "$SOURCE/Frameworks"/*.dylib; do
    sign "$DESTINATION/Frameworks/${library:t}"
done
sign --entitlements "$ENTITLEMENTS" "$DESTINATION/MacOS/qemu-system-aarch64"
