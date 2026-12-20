#!/usr/bin/env bash
#
# Build a signed, notarized, stapled .dmg of imvault. Apple Silicon only
# (matches build-sidecar.sh's PYTHON_ARCH).
#
# Prerequisites (one-time):
#   - Developer ID Application cert in the shared ci-signing keychain. On this
#     Mac, login keychain codesigning fails from non-interactive shells with
#     errSecInternalComponent. This script re-runs itself under the shared
#     helper ~/.claude/bin/with-signing-keychain, which unlocks that keychain
#     for this run only (myvota-ios docs/headless-codesign-setup.md,
#     "Code signing" in ~/.claude/CLAUDE.md). No password is needed here.
#   - notarytool profile cached:
#       xcrun notarytool store-credentials imvault-notary \
#         --key <path-to-AuthKey.p8> --key-id <KEY_ID> --issuer <ISSUER_UUID>
#
# Options:
#   --skip-notarize   Stop after the DMG is created and signed; skip the
#                     5-minute notary submission + staple. Useful for
#                     iterating on signing locally.
#   --identity STR    Override the Developer ID identity (default below).
#   --profile STR     Override the notarytool keychain profile name.
#
# Outputs build/imvault-<VERSION>.dmg.

set -euo pipefail

# Code signing: never unlock keychains here. On the build Mac (where the CI
# keychain exists) re-run under the shared helper,
# which unlocks ci-signing for this run, puts it first in the search list (so
# codesign picks its Developer ID identity over the login keychain's), and
# locks it again afterwards.
if [[ -z "${CI_SIGNING_ACTIVE:-}" && -f "$HOME/Library/Keychains/ci-signing.keychain-db" ]]; then
    exec "$HOME/.claude/bin/with-signing-keychain" "$(cd "$(dirname "$0")" && pwd)/$(basename "$0")" "$@"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$REPO_ROOT"

SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Appdromeda Technologies Inc. (42WA4984A7)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-imvault-notary}"
SKIP_NOTARIZE=0

while [ $# -gt 0 ]; do
    case "$1" in
        --skip-notarize) SKIP_NOTARIZE=1; shift ;;
        --identity)      SIGN_IDENTITY="$2"; shift 2 ;;
        --profile)       NOTARY_PROFILE="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,/^$/{ /^# /s/^# \{0,1\}//p; }' "$0"
            exit 0
            ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
done

# --- Sanity checks ------------------------------------------------------------

echo "[release] checking prerequisites..."
if ! security find-identity -v -p codesigning 2>/dev/null | grep -q "Developer ID Application"; then
    echo "[release] ERROR: no 'Developer ID Application' cert visible to codesign." >&2
    echo "  Verify with: security find-identity -v -p codesigning" >&2
    exit 1
fi

if ! command -v xcodegen >/dev/null 2>&1; then
    echo "[release] ERROR: xcodegen not installed. brew install xcodegen" >&2
    exit 1
fi

# --- Generate Xcode project ---------------------------------------------------

echo "[release] xcodegen generate..."
xcodegen generate >/dev/null

# --- Build Release ------------------------------------------------------------

BUILD_DIR="${REPO_ROOT}/build/release"
rm -rf "$BUILD_DIR"

echo "[release] xcodebuild Release (this includes the sidecar build + codesigning the runtime)..."
xcodebuild \
    -project ImvaultApp.xcodeproj \
    -scheme ImvaultApp \
    -configuration Release \
    -destination 'platform=macOS' \
    -derivedDataPath "$BUILD_DIR" \
    CODE_SIGN_IDENTITY="$SIGN_IDENTITY" \
    build 2>&1 | grep -E "(error:|warning:|\\*\\* BUILD|Codesign|codesign-runtime|sidecar)" || true

APP_PATH="${BUILD_DIR}/Build/Products/Release/imvault.app"
if [ ! -d "$APP_PATH" ]; then
    echo "[release] ERROR: $APP_PATH not produced by xcodebuild" >&2
    exit 1
fi

# --- Verify the .app signature chain ------------------------------------------

echo "[release] verifying .app signature (deep + strict)..."
codesign --verify --deep --strict --verbose=1 "$APP_PATH" 2>&1 | grep -v "^--" || true

if ! codesign --verify --deep --strict "$APP_PATH" >/dev/null 2>&1; then
    echo "[release] ERROR: .app signature verification failed" >&2
    exit 1
fi

# Confirm hardened runtime + Developer ID on the outer .app.
codesign --display --verbose=2 "$APP_PATH" 2>&1 | grep -E "Authority|flags" | head -5

# --- Build the DMG ------------------------------------------------------------

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist")"
DMG_PATH="${REPO_ROOT}/build/imvault-${VERSION}.dmg"
STAGING_DIR="${BUILD_DIR}/dmg-staging"

if ! command -v create-dmg >/dev/null 2>&1; then
    echo "[release] ERROR: create-dmg not installed. brew install create-dmg" >&2
    exit 1
fi

rm -f "$DMG_PATH"
rm -rf "$STAGING_DIR"
mkdir -p "$STAGING_DIR"
cp -R "$APP_PATH" "$STAGING_DIR/"
# create-dmg adds the Applications shortcut itself via --app-drop-link;
# don't pre-create one or it'll appear duplicated in the window.

echo "[release] create-dmg ..."
create-dmg \
    --volname "imvault" \
    --background "${REPO_ROOT}/scripts/dmg-background.png" \
    --window-size 600 400 \
    --window-pos 200 120 \
    --icon-size 128 \
    --icon "imvault.app" 150 180 \
    --app-drop-link 450 180 \
    --hide-extension "imvault.app" \
    --no-internet-enable \
    "$DMG_PATH" \
    "$STAGING_DIR"

# --- Sign the DMG -------------------------------------------------------------

echo "[release] signing DMG..."
codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG_PATH"

if [ "$SKIP_NOTARIZE" -eq 1 ]; then
    echo ""
    echo "[release] --skip-notarize set; stopping after sign."
    echo "[release] DMG (signed, NOT notarized): $DMG_PATH"
    exit 0
fi

# --- Notarize -----------------------------------------------------------------

echo "[release] submitting to notarytool (typically 1–5 minutes)..."
xcrun notarytool submit "$DMG_PATH" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait

# --- Staple -------------------------------------------------------------------

echo "[release] stapling..."
xcrun stapler staple "$DMG_PATH"

# --- Final verification -------------------------------------------------------

echo "[release] verifying with Gatekeeper..."
spctl --assess --type open --context context:primary-signature -vv "$DMG_PATH"

echo ""
echo "[release] ✅ DONE"
echo "[release]    DMG: $DMG_PATH"
echo "[release]    Size: $(du -h "$DMG_PATH" | awk '{print $1}')"
echo "[release]    Version: $VERSION"
echo ""
echo "Attach to a GitHub release with:"
echo "  gh release create v$VERSION --repo appdromeda-tech/imvault-mac \\"
echo "    --title \"imvault $VERSION\" --notes \"...\" \\"
echo "    $DMG_PATH"
