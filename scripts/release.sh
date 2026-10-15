#!/bin/bash
set -euo pipefail

PROJECT_DIR=$(cd "$(dirname "$0")/.." && pwd)
if [[ $# == 1 && ( "$1" == --help || "$1" == -h ) ]]; then
    echo "Uso: $0 <version> [directorio-build]"
    echo "Prepara y verifica un DMG local; el versionado y la publicación se gestionan manualmente."
    exit 0
fi
if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "Uso: $0 <version> [directorio-build]" >&2
    exit 2
fi
VERSION="${1#v}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || "${2:-}" == -* ]]; then
    echo "Se requiere una versión MAJOR.MINOR.PATCH y un directorio opcional. No se admiten flags de publicación." >&2
    exit 2
fi

CHANGELOG="$PROJECT_DIR/CHANGELOG.md"
if ! awk -v version="[$VERSION]" '$1 == "##" && $2 == version { found = 1 } END { exit !found }' "$CHANGELOG"; then
    echo "Falta la sección [$VERSION] en CHANGELOG.md." >&2
    exit 1
fi
if ! grep -Fq "[$VERSION]:" "$CHANGELOG"; then
    echo "Falta el enlace de comparación de [$VERSION] en CHANGELOG.md." >&2
    exit 1
fi

exec bash "$PROJECT_DIR/scripts/build-dmg.sh" "$VERSION" "${2:-$PROJECT_DIR/build-release}"
