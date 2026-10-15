#!/bin/bash
set -euo pipefail

if [[ $# != 2 || -z "${1:-}" || -z "${2:-}" ]]; then
    echo "Uso: $0 <Notchly.app> <salida.dmg>" >&2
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

STAGING=$(mktemp -d "$OUTPUT_DIR/.notchly-dmg.XXXXXX")
trap 'rm -rf "$STAGING"' EXIT
codesign --force --sign - --deep --timestamp=none "$APP_PATH"
codesign --verify --deep --strict "$APP_PATH"
mkdir "$STAGING/content"
ditto "$APP_PATH" "$STAGING/content/Notchly.app"
ln -s /Applications "$STAGING/content/Applications"
codesign --verify --deep --strict "$STAGING/content/Notchly.app"
hdiutil create -volname Notchly -srcfolder "$STAGING/content" -ov -format UDZO "$STAGING/Notchly.dmg"
hdiutil verify "$STAGING/Notchly.dmg"
mv -f "$STAGING/Notchly.dmg" "$DMG_PATH"
echo "DMG verificado: $DMG_PATH"
