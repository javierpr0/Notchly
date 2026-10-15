#!/bin/bash
set -euo pipefail

PROJECT_DIR=$(cd "$(dirname "$0")/.." && pwd)
if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "Uso: $0 <version> [directorio-build]" >&2
    exit 2
fi
VERSION="${1#v}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || "${2:-}" == -* ]]; then
    echo "Se requiere una versión MAJOR.MINOR.PATCH y un directorio opcional." >&2
    exit 2
fi
BUILD_DIR="${2:-$PROJECT_DIR/build-release}"
mkdir -p "$BUILD_DIR"
BUILD_DIR=$(cd "$BUILD_DIR" && pwd)

bash "$PROJECT_DIR/scripts/verify.sh" "$BUILD_DIR"
xcodebuild -project "$PROJECT_DIR/Notchy.xcodeproj" \
    -scheme Notchy \
    -configuration Release \
    -derivedDataPath "$BUILD_DIR" \
    -destination 'generic/platform=macOS' \
    -disableAutomaticPackageResolution \
    -onlyUsePackageVersionsFromResolvedFile \
    MARKETING_VERSION="$VERSION" \
    CURRENT_PROJECT_VERSION="$VERSION" \
    CODE_SIGN_IDENTITY=- \
    CODE_SIGNING_REQUIRED=NO \
    build

APP_PATH="$BUILD_DIR/Build/Products/Release/Notchly.app"
for key in CFBundleShortVersionString CFBundleVersion; do
    value=$(/usr/libexec/PlistBuddy -c "Print :$key" "$APP_PATH/Contents/Info.plist")
    if [[ "$value" != "$VERSION" ]]; then
        echo "La versión del bundle no coincide con $VERSION ($key)." >&2
        exit 1
    fi
done
bash "$PROJECT_DIR/scripts/package-dmg.sh" "$APP_PATH" "$BUILD_DIR/Notchly.dmg"
