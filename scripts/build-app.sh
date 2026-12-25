#!/usr/bin/env bash
#
# build-app.sh — Build Utter.app and (optionally) package it as a DMG.
#
# Uses xcodebuild (not bare swift build) so that Metal shaders required
# by mlx-swift are compiled into default.metallib.
#
# Usage:
#   ./scripts/build-app.sh              # build .app + .dmg
#   ./scripts/build-app.sh --app-only   # build .app only
#   ./scripts/build-app.sh --updates --sign=IDENTITY
#                                       # arm the in-app updater with the committed
#                                       # Resources/UpdateInfo.plist (release builds only)
#   ./scripts/build-app.sh --help       # show help
#
# Requirements:
#   - macOS with Xcode (full install, not just CLI tools)
#   - Swift 6.0+
#   - Python 3.10+ (DMG packaging only; pinned tools are cached under .build)
#

set -euo pipefail

# ─── Configuration ──────────────────────────────────────────────────────────────

APP_NAME="Utter"
BUILD_PRODUCT="OpenType"
SCHEME_NAME="OpenType"
BUNDLE_ID="com.opentype.voiceinput"
CLI_HELPER_NAME="opentype-cli"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/embed-sparkle.sh
source "${SCRIPT_DIR}/embed-sparkle.sh"
# shellcheck source=scripts/update-options.sh
source "${SCRIPT_DIR}/update-options.sh"

# Shallow/tagless development checkouts use 0.0.0. Public release tags are
# validated separately by release-version.sh and passed explicitly.
if [ -z "${VERSION:-}" ]; then
    VERSION="$("${SCRIPT_DIR}/build-version.sh" "${PROJECT_DIR}")"
fi

DERIVED_DATA="${PROJECT_DIR}/.build/xcode"
DIST_DIR="${PROJECT_DIR}/dist"
ICON_WORK_DIR="${PROJECT_DIR}/.build/AppIcon.work"
OFFLINE_CACHE=""
APP_ONLY=false
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
UPDATES=false
UPDATE_INFO=""
ALLOW_LOOPBACK_FEED=false

# ─── Parse arguments ────────────────────────────────────────────────────────────

for arg in "$@"; do
    case "$arg" in
        --app-only)  APP_ONLY=true ;;
        --version=*) VERSION="${arg#*=}" ;;
        --sign=*)    SIGN_IDENTITY="${arg#*=}" ;;
        --derived-data=*)
            DERIVED_DATA="${arg#*=}"
            ICON_WORK_DIR="${DERIVED_DATA}/AppIcon.work"
            ;;
        --dist-dir=*) DIST_DIR="${arg#*=}" ;;
        --offline-cache=*) OFFLINE_CACHE="${arg#*=}" ;;
        --updates)   UPDATES=true ;;
        --update-info=*) UPDATE_INFO="${arg#*=}" ;;
        --allow-loopback-feed) ALLOW_LOOPBACK_FEED=true ;;
        --help|-h)
            echo "Usage: $0 [--version=X.Y.Z] [--app-only] [--sign=IDENTITY] [--updates [--update-info=PLIST]] [--help]"
            echo ""
            echo "  --version=X.Y.Z    Set version (default: latest git tag, or \$VERSION env)"
            echo "  --app-only         Build .app bundle only, skip DMG creation"
            echo "  --sign=IDENTITY    Code signing identity (default: auto-detect)"
            echo "                     Use '--sign=-' to force ad-hoc signing"
            echo "  --derived-data=PATH  Override Xcode and icon build directories"
            echo "  --dist-dir=PATH      Override the assembled artifact directory"
            echo "  --offline-cache=PATH Use prepared scratch/packagecache/config/security directories"
            echo "  --updates          Arm the in-app updater with the committed"
            echo "                     Resources/UpdateInfo.plist and a real signing identity."
            echo "                     Override the template with --update-info=PLIST."
            echo "                     Without --updates the app never checks for updates."
            echo "  --allow-loopback-feed  Accept an http loopback feed (rehearsal builds only)"
            echo "  --help             Show this help"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg"
            exit 1
            ;;
    esac
done

BUILD_DIR="${DERIVED_DATA}/Build/Products/Release"
validate_update_options

if [ -z "$SIGN_IDENTITY" ]; then
    for candidate in "Developer ID Application" "Apple Development" "Utter Signing" "OpenType Signing"; do
        if security find-identity -v -p codesigning 2>/dev/null | grep -q "$candidate"; then
            SIGN_IDENTITY="$candidate"
            break
        fi
    done
fi
require_updater_identity
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
DMG_PATH="${DIST_DIR}/${APP_NAME}-${VERSION}.dmg"
DMG_VOLUME_NAME="${APP_NAME} ${VERSION}"

# ─── Helpers ────────────────────────────────────────────────────────────────────

step() { echo ""; echo "▶ $1"; }
done_msg() { echo "  ✓ $1"; }

if [ "$(printf '%s' "$CLI_HELPER_NAME" | tr '[:upper:]' '[:lower:]')" = \
     "$(printf '%s' "$APP_NAME" | tr '[:upper:]' '[:lower:]')" ] && \
   [ "$CLI_HELPER_NAME" != "$APP_NAME" ]; then
    echo "error: CLI helper name '${CLI_HELPER_NAME}' conflicts with app executable '${APP_NAME}' on case-insensitive filesystems" >&2
    exit 1
fi

# ─── Step 1: Build with xcodebuild (Universal Binary) ─────────────────────────

step "Building ${APP_NAME} (Release, arm64)…"
cd "${PROJECT_DIR}"
XCODE_FLAGS=(-scheme "${SCHEME_NAME}" -configuration Release
    -derivedDataPath "${DERIVED_DATA}" -destination 'platform=macOS'
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO build -quiet)
CLI_FLAGS=(-c release --product OpenTypeCLI --arch arm64)
if [ -n "$OFFLINE_CACHE" ]; then
    for directory in scratch packagecache config security; do
        [ -d "$OFFLINE_CACHE/$directory" ] || {
            echo "error: missing prepared offline cache directory: $OFFLINE_CACHE/$directory" >&2
            exit 1
        }
    done
    [ -s "$OFFLINE_CACHE/config/mirrors.json" ] || {
        echo "error: missing offline package mirrors" >&2
        exit 1
    }
    export SWIFTPM_MIRROR_CONFIG="$OFFLINE_CACHE/config/mirrors.json"
    export GIT_ALLOW_PROTOCOL=file GIT_TERMINAL_PROMPT=0
    XCODE_FLAGS+=(-clonedSourcePackagesDirPath "$OFFLINE_CACHE/scratch"
        -packageCachePath "$OFFLINE_CACHE/packagecache"
        -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates)
    CLI_FLAGS+=(--scratch-path "$OFFLINE_CACHE/scratch" --cache-path "$OFFLINE_CACHE/packagecache"
        --config-path "$OFFLINE_CACHE/config" --security-path "$OFFLINE_CACHE/security"
        --disable-netrc --disable-keychain --skip-update --disable-prefetching
        --disable-experimental-prebuilts --force-resolved-versions --manifest-cache shared)
fi
xcodebuild "${XCODE_FLAGS[@]}"
done_msg "Build succeeded"

step "Building Utter CLI helper (Release, arm64)…"
swift build "${CLI_FLAGS[@]}"
CLI_BUILD_DIR="$(swift build "${CLI_FLAGS[@]}" --show-bin-path)"
done_msg "CLI helper built"

# ─── Step 2: Assemble .app bundle ───────────────────────────────────────────────

step "Assembling ${APP_NAME}.app…"

rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"

# Binary
cp "${BUILD_DIR}/${BUILD_PRODUCT}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
cp "${CLI_BUILD_DIR}/OpenTypeCLI" "${APP_BUNDLE}/Contents/MacOS/${CLI_HELPER_NAME}"

# Info.plist (with version injected)
cp "${PROJECT_DIR}/Resources/Info.plist" "${APP_BUNDLE}/Contents/"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION}" "${APP_BUNDLE}/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${VERSION}"           "${APP_BUNDLE}/Contents/Info.plist"

merge_update_keys "${APP_BUNDLE}"

# PkgInfo
echo -n "APPL????" > "${APP_BUNDLE}/Contents/PkgInfo"

# Copy ALL resource bundles produced by xcodebuild (includes Metal shaders)
for bundle in "${BUILD_DIR}"/*.bundle; do
    [ -d "$bundle" ] || continue
    cp -R "$bundle" "${APP_BUNDLE}/Contents/Resources/"
done

# The executable links Sparkle, so the framework ships in every build; only --updates arms it.
embed_sparkle "${APP_BUNDLE}" "$(find_sparkle_framework "${DERIVED_DATA}/SourcePackages/artifacts")"

done_msg "App bundle assembled"

# ─── Step 3: Build AppIcon asset catalog (system appearances) ───────────────────

step "Building AppIcon asset catalog (system appearances)…"

ICON_RESOURCE_DIR="${PROJECT_DIR}/Sources/UtterPresentation/Resources"
ICON_COMPOSER_DIR="${ICON_RESOURCE_DIR}/AppIcon.icon"
ACTOOL_OUT_DIR="${ICON_WORK_DIR}/compiled"

rm -rf "${ICON_WORK_DIR}"
mkdir -p "${ACTOOL_OUT_DIR}"

xcrun actool "${ICON_COMPOSER_DIR}" \
    --compile "${ACTOOL_OUT_DIR}" \
    --platform macosx \
    --minimum-deployment-target 26.0 \
    --app-icon AppIcon \
    --include-all-app-icons \
    --output-partial-info-plist "${ICON_WORK_DIR}/Assets-partial.plist" \
    --output-format human-readable-text \
    >/dev/null

cp "${ACTOOL_OUT_DIR}/Assets.car" "${APP_BUNDLE}/Contents/Resources/"
cp "${ACTOOL_OUT_DIR}/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"

# Keep .icns files for Finder/LaunchServices and for the in-app preview in
# AboutView/SettingsView, which read these via Bundle.
cp "${ICON_RESOURCE_DIR}/AppIconLight.icns" "${APP_BUNDLE}/Contents/Resources/AppIconLight.icns"
cp "${ICON_RESOURCE_DIR}/AppIconDark.icns" "${APP_BUNDLE}/Contents/Resources/AppIconDark.icns"
done_msg "AppIcon compiled to Assets.car (system appearances)"

# ─── Step 4: Code sign ───────────────────────────────────────────────────────

step "Code signing (hardened runtime + entitlements)…"

ENTITLEMENTS="${PROJECT_DIR}/Resources/OpenType.entitlements"

# Pass 1 keeps the historical --deep flags for the helper and resource bundles. Pass 2 re-signs
# Sparkle without entitlements. Pass 3 re-seals the app over the changed nested signatures.
SIGN_FLAGS=(--force --deep --options runtime --entitlements "$ENTITLEMENTS")
SEAL_FLAGS=(--force --options runtime --entitlements "$ENTITLEMENTS")

if [ -n "$SIGN_IDENTITY" ] && [ "$SIGN_IDENTITY" != "-" ]; then
    codesign "${SIGN_FLAGS[@]}" --sign "$SIGN_IDENTITY" "${APP_BUNDLE}"
    sign_sparkle "${APP_BUNDLE}" "$SIGN_IDENTITY"
    codesign "${SEAL_FLAGS[@]}" --sign "$SIGN_IDENTITY" "${APP_BUNDLE}"
    done_msg "Signed with: $SIGN_IDENTITY (hardened runtime)"
else
    codesign "${SIGN_FLAGS[@]}" --sign - "${APP_BUNDLE}"
    sign_sparkle "${APP_BUNDLE}" -
    codesign "${SEAL_FLAGS[@]}" --sign - "${APP_BUNDLE}"
    done_msg "Signed (ad-hoc, hardened runtime)"
    echo "  ⚠ Ad-hoc signing: first launch on other machines may require:"
    echo "    xattr -cr Utter.app"
fi

# ─── Step 5: Create DMG ────────────────────────────────────────────────────────

set_updater_verify_args

if [ "$APP_ONLY" = true ]; then
    "${SCRIPT_DIR}/verify-release-artifact.sh" \
        --app "${APP_BUNDLE}" \
        --version "${VERSION}" \
        ${VERIFY_UPDATER_ARGS[@]+"${VERIFY_UPDATER_ARGS[@]}"}
    echo ""
    echo "═══════════════════════════════════════════════════"
    echo "  Done!  ${APP_BUNDLE}"
    echo "═══════════════════════════════════════════════════"
    exit 0
fi

step "Creating DMG…"

rm -f "${DMG_PATH}"

DMG_BACKGROUND_DIR="${DERIVED_DATA}/dmg-background"
DMG_TOOLS_DIR="${DERIVED_DATA}/dmg-tools"
DMG_TOOLS_STAMP="${DMG_TOOLS_DIR}/.utter-dmg-tools-1.6.7"

rm -rf "${DMG_BACKGROUND_DIR}"
mkdir -p "${DMG_BACKGROUND_DIR}"
swift "${SCRIPT_DIR}/generate-dmg-background.swift" \
    "${DMG_BACKGROUND_DIR}/installer-background.png" 1
swift "${SCRIPT_DIR}/generate-dmg-background.swift" \
    "${DMG_BACKGROUND_DIR}/installer-background@2x.png" 2

if [ ! -f "${DMG_TOOLS_STAMP}" ]; then
    rm -rf "${DMG_TOOLS_DIR}"
    mkdir -p "${DMG_TOOLS_DIR}"
    python3 -m pip install \
        --disable-pip-version-check \
        --no-deps \
        --only-binary=:all: \
        --require-hashes \
        --target "${DMG_TOOLS_DIR}" \
        -r "${SCRIPT_DIR}/dmg-requirements.txt" \
        -q
    touch "${DMG_TOOLS_STAMP}"
fi

PYTHONPATH="${DMG_TOOLS_DIR}" python3 -m dmgbuild \
    -s "${SCRIPT_DIR}/dmg-settings.py" \
    -D application="${APP_BUNDLE}" \
    -D background="${DMG_BACKGROUND_DIR}/installer-background.png" \
    -D volume_icon="${APP_BUNDLE}/Contents/Resources/AppIcon.icns" \
    "${DMG_VOLUME_NAME}" \
    "${DMG_PATH}"

done_msg "DMG created"

"${SCRIPT_DIR}/verify-release-artifact.sh" \
    --app "${APP_BUNDLE}" \
    --dmg "${DMG_PATH}" \
    --version "${VERSION}" \
    ${VERIFY_UPDATER_ARGS[@]+"${VERIFY_UPDATER_ARGS[@]}"}

# ─── Summary ────────────────────────────────────────────────────────────────────

echo ""
echo "═══════════════════════════════════════════════════"
echo "  App:  ${APP_BUNDLE}"
echo "  DMG:  ${DMG_PATH}"
echo ""
echo "  To install: open ${DMG_PATH}"
echo "═══════════════════════════════════════════════════"
