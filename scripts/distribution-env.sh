#!/bin/bash

NOTCHLY_TEAM_ID=9Y4W6PM474
NOTCHLY_DEVELOPER_ID="Developer ID Application: Ticketero LLC ($NOTCHLY_TEAM_ID)"

load_distribution_env() {
    local config="${NOTCHLY_SIGNING_ENV:-$HOME/.kestro/release.env}"
    local line key value
    if [[ -f "$config" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            key="${line%%=*}"
            case "$key" in
                APPLE_SIGNING_IDENTITY|APPLE_API_KEY|APPLE_API_ISSUER|APPLE_API_KEY_PATH)
                    if [[ -z "${!key:-}" ]]; then
                        value="${line#*=}"
                        if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then
                            value="${value:1:${#value}-2}"
                        fi
                        printf -v "$key" '%s' "$value"
                        export "$key"
                    fi
                    ;;
            esac
        done < "$config"
    fi

    if [[ "${APPLE_SIGNING_IDENTITY:-}" != "$NOTCHLY_DEVELOPER_ID" ]]; then
        echo "Se requiere la identidad Developer ID Application de Ticketero LLC." >&2
        return 1
    fi
    if [[ -z "${APPLE_API_KEY:-}" || -z "${APPLE_API_ISSUER:-}" ||
          -z "${APPLE_API_KEY_PATH:-}" || ! -f "$APPLE_API_KEY_PATH" ]]; then
        echo "Falta la configuración privada de notarización de Apple." >&2
        return 1
    fi
}
