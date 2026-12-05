#!/bin/bash
set -euo pipefail

if [[ $# != 2 || -z "${1:-}" || -z "${2:-}" ]]; then
    echo "Uso: $0 <Notchly.app firmado> <salida.dmg>" >&2
    exit 2
fi
APP_DIR=$(cd "$(dirname "$1")" && pwd)
APP_PATH="$APP_DIR/$(basename "$1")"
if [[ ! -d "$APP_PATH" || ! -f "$APP_PATH/Contents/Info.plist" ]]; then
    echo "Se requiere un bundle de aplicación válido." >&2
    exit 1
fi
OUTPUT_DIR=$(dirname "$2")
mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR=$(cd "$OUTPUT_DIR" && pwd)
DMG_PATH="$OUTPUT_DIR/$(basename "$2")"
if [[ -e "$DMG_PATH" && ! -f "$DMG_PATH" ]]; then
    echo "La ruta del DMG debe ser un archivo." >&2
    exit 1
fi

source "$(dirname "$0")/distribution-env.sh"
load_distribution_env
STAGING=$(mktemp -d "$OUTPUT_DIR/.notchly-dmg.XXXXXX")
MOUNTED=0
MOUNT_DIR=""
cleanup() {
    if [[ "$MOUNTED" == 1 ]]; then
        hdiutil detach "$MOUNT_DIR" -quiet
    fi
    if [[ -n "$MOUNT_DIR" ]]; then
        rmdir "$MOUNT_DIR"
    fi
    rm -rf "$STAGING"
}
trap cleanup EXIT

verify_identity() {
    local artifact="$1" require_runtime="$2" metadata
    metadata=$(codesign --display --verbose=4 "$artifact" 2>&1)
    if ! grep -Fxq "Authority=$NOTCHLY_DEVELOPER_ID" <<< "$metadata" ||
       ! grep -Fxq "TeamIdentifier=$NOTCHLY_TEAM_ID" <<< "$metadata"; then
        echo "El artefacto no está firmado con Developer ID de Ticketero LLC." >&2
        return 1
    fi
    if ! grep -q '^Timestamp=' <<< "$metadata"; then
        echo "La firma no tiene timestamp seguro." >&2
        return 1
    fi
    if [[ "$require_runtime" == 1 ]] && ! grep -Eq 'flags=.*\(runtime\)' <<< "$metadata"; then
        echo "El bundle no tiene hardened runtime." >&2
        return 1
    fi
}

verify_app() {
    codesign --verify --deep --strict "$1"
    verify_identity "$1" 1
}

sign_nested_code() {
    local app="$1" item description
    local frameworks="$app/Contents/Frameworks"
    if [[ -d "$frameworks" ]]; then
        # Sparkle's binary distribution includes ad-hoc-signed helpers.
        # Sign native leaf binaries, then enclosing bundles, then the app.
        find "$frameworks" -type f \( -perm +111 -o -name '*.dylib' \) -print0 > "$STAGING/native-files"
        while IFS= read -r -d '' item; do
            description=$(file -b "$item")
            if [[ "$description" == *Mach-O* ]]; then
                codesign --force --sign "$APPLE_SIGNING_IDENTITY" --timestamp --options runtime \
                    --preserve-metadata=identifier,entitlements "$item"
            fi
        done < "$STAGING/native-files"
        find "$frameworks" -depth -type d \( -name '*.app' -o -name '*.xpc' -o -name '*.framework' \) -print0 > "$STAGING/code-bundles"
        while IFS= read -r -d '' item; do
            codesign --force --sign "$APPLE_SIGNING_IDENTITY" --timestamp --options runtime \
                --preserve-metadata=identifier,entitlements "$item"
        done < "$STAGING/code-bundles"
    fi
    codesign --force --sign "$APPLE_SIGNING_IDENTITY" --timestamp --options runtime \
        --preserve-metadata=identifier,entitlements "$app"
    verify_app "$app"
    if [[ -d "$frameworks" ]]; then
        while IFS= read -r -d '' item; do
            description=$(file -b "$item")
            if [[ "$description" == *Mach-O* ]]; then
                codesign --verify --strict "$item"
                verify_identity "$item" 1
            fi
        done < "$STAGING/native-files"
    fi
}

notarize() {
    local artifact="$1" receipt="$2"
    xcrun notarytool submit "$artifact" --key "$APPLE_API_KEY_PATH" \
        --key-id "$APPLE_API_KEY" --issuer "$APPLE_API_ISSUER" \
        --wait --timeout 20m --output-format json > "$receipt"
    python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print("Notarization:", r.get("status", "unknown"), r.get("id", "")); sys.exit(0 if r.get("status") == "Accepted" else 1)' "$receipt"
}

verify_app "$APP_PATH"
sign_nested_code "$APP_PATH"
ditto -c -k --keepParent "$APP_PATH" "$STAGING/Notchly.zip"
notarize "$STAGING/Notchly.zip" "$STAGING/app-notary.json"
xcrun stapler staple "$APP_PATH"
xcrun stapler validate "$APP_PATH"
verify_app "$APP_PATH"
spctl --assess --type execute --verbose=2 "$APP_PATH"

mkdir "$STAGING/content"
ditto "$APP_PATH" "$STAGING/content/Notchly.app"
ln -s /Applications "$STAGING/content/Applications"
verify_app "$STAGING/content/Notchly.app"
xcrun stapler validate "$STAGING/content/Notchly.app"
hdiutil create -volname Notchly -srcfolder "$STAGING/content" -ov -format UDZO "$STAGING/Notchly.dmg"
codesign --force --sign "$APPLE_SIGNING_IDENTITY" --timestamp "$STAGING/Notchly.dmg"
notarize "$STAGING/Notchly.dmg" "$STAGING/dmg-notary.json"
xcrun stapler staple "$STAGING/Notchly.dmg"
xcrun stapler validate "$STAGING/Notchly.dmg"
codesign --verify --strict "$STAGING/Notchly.dmg"
verify_identity "$STAGING/Notchly.dmg" 0
hdiutil verify "$STAGING/Notchly.dmg"
spctl --assess --type open --context context:primary-signature --verbose=2 "$STAGING/Notchly.dmg"

# Mount in the macOS temporary filesystem; custom mountpoints on external
# volumes can be refused by Disk Arbitration even for a valid image.
MOUNT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/notchly-mount.XXXXXX")
hdiutil attach "$STAGING/Notchly.dmg" -readonly -nobrowse -mountpoint "$MOUNT_DIR"
MOUNTED=1
verify_app "$MOUNT_DIR/Notchly.app"
xcrun stapler validate "$MOUNT_DIR/Notchly.app"
spctl --assess --type execute --verbose=2 "$MOUNT_DIR/Notchly.app"
hdiutil detach "$MOUNT_DIR" -quiet
MOUNTED=0
rmdir "$MOUNT_DIR"
MOUNT_DIR=""

mv -f "$STAGING/Notchly.dmg" "$DMG_PATH"
echo "DMG firmado, notarizado y verificado: $DMG_PATH"
