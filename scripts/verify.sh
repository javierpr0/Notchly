#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
DERIVED_DATA=${1:-"${TMPDIR:-/tmp}/notchly-verification"}
mkdir -p "$DERIVED_DATA"
DERIVED_DATA=$(cd "$DERIVED_DATA" && pwd)
XCODE_ARGS=(-project Notchy.xcodeproj -derivedDataPath "$DERIVED_DATA"
    -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile
    CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=-)

xcodebuild test "${XCODE_ARGS[@]}" -scheme NotchlyTests -destination 'platform=macOS'
python3 -m unittest discover -s scripts/tests -v
xcodebuild "${XCODE_ARGS[@]}" -scheme Notchy -configuration Debug -destination 'generic/platform=macOS' build
python3 docs/terminal_security_checks_2026_10_14.py --products "$DERIVED_DATA/Build/Products/Debug"
python3 docs/file_access_checks_2026_10_14.py
xcodebuild "${XCODE_ARGS[@]}" -scheme Notchy -configuration Release -destination 'generic/platform=macOS' build
