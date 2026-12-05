#!/usr/bin/env bash
#
# Run the OpenFGA CLI with a short-lived Authentik access token.
#
# Usage:
#   ./scripts/fga-openfga.sh store list
#   ./scripts/fga-openfga.sh store create --name demo
#
# The token is cached until shortly before it expires, so only the first call
# in a token lifetime pays the port-forward and token-exchange cost.
#
# Environment overrides:
#   FGA_API_URL           OpenFGA API URL (default: https://openfga.rya-bebop.ts.net)
#   OPENFGA_AUTH_DOMAIN   Authentik domain (default: read from cluster-secrets)
#   OPENFGA_APP_PASSWORD  App password (default: read from the SOPS blueprint)
set -o errexit -o pipefail

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(cd -- "$(dirname -- "${SCRIPT_PATH}")" && pwd)"
ROOT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
API_URL="${FGA_API_URL:-https://openfga.rya-bebop.ts.net}"
CACHE_DIR="${XDG_CACHE_HOME:-${HOME}/.cache}/openfga"
TOKEN_CACHE="${CACHE_DIR}/token"
PF_PID=""

cleanup() {
    if [[ -n "${PF_PID}" ]]; then
        kill "${PF_PID}" 2>/dev/null || true
        wait "${PF_PID}" 2>/dev/null || true
    fi
}
trap cleanup EXIT

for binary in fga kubectl curl jq python3; do
    command -v "${binary}" >/dev/null || {
        echo "missing required binary: ${binary}" >&2
        exit 1
    }
done

if [[ -z "${OPENFGA_APP_PASSWORD:-}" ]]; then
    for binary in sops yq; do
        command -v "${binary}" >/dev/null || {
            echo "missing required binary: ${binary}" >&2
            exit 1
        }
    done
    OPENFGA_APP_PASSWORD="$(
        sops -d "${ROOT_DIR}/kubernetes/core/authentik/authentik/app/blueprint-openfga.sops.yaml" |
            yq -r '.stringData."openfga.yaml"' |
            yq -r '.entries[] | select(.model == "authentik_core.token") | .attrs.key'
    )"
fi
[[ -n "${OPENFGA_APP_PASSWORD}" ]] || {
    echo "could not read the OpenFGA app password" >&2
    exit 1
}

if [[ -z "${OPENFGA_AUTH_DOMAIN:-}" ]]; then
    OPENFGA_AUTH_DOMAIN="$(
        kubectl -n flux-system get secret cluster-secrets -o jsonpath='{.data.SECRET_DOMAIN}' | base64 -d
    )"
fi
[[ -n "${OPENFGA_AUTH_DOMAIN}" ]] || {
    echo "could not determine the Authentik domain" >&2
    exit 1
}

token_is_valid() {
    [[ -s "${TOKEN_CACHE}" ]] || return 1
    python3 - "${TOKEN_CACHE}" <<'PY'
import base64
import json
import sys
import time

try:
    token = open(sys.argv[1], encoding="utf-8").read().strip()
    payload = token.split(".")[1]
    payload += "=" * (-len(payload) % 4)
    claims = json.loads(base64.urlsafe_b64decode(payload))
    exp = int(claims["exp"])
    audience = claims.get("aud")
    issuer = claims.get("iss", "")
except Exception:
    sys.exit(1)

if isinstance(audience, list):
    audience_ok = "openfga" in audience
else:
    audience_ok = audience == "openfga"

issuer_ok = issuer.endswith("/application/o/openfga/")
sys.exit(0 if audience_ok and issuer_ok and exp - int(time.time()) > 60 else 1)
PY
}

fetch_token() {
    local auth_port token

    auth_port="$(
        python3 - <<'PY'
import socket

with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    print(sock.getsockname()[1])
PY
    )"

    kubectl -n authentik port-forward svc/authentik-server "${auth_port}:80" >/dev/null 2>&1 &
    PF_PID=$!

    for _ in $(seq 1 30); do
        if curl -fsS -o /dev/null -H "Host: auth.${OPENFGA_AUTH_DOMAIN}" \
            "http://127.0.0.1:${auth_port}/-/health/live/" 2>/dev/null; then
            break
        fi
        sleep 1
    done

    token="$(
        curl -fsS -X POST "http://127.0.0.1:${auth_port}/application/o/token/" \
            -H "Host: auth.${OPENFGA_AUTH_DOMAIN}" \
            -H 'X-Forwarded-Proto: https' \
            -H 'Content-Type: application/x-www-form-urlencoded' \
            --data-urlencode 'grant_type=client_credentials' \
            --data-urlencode 'client_id=openfga' \
            --data-urlencode 'username=openfga-service' \
            --data-urlencode "password=${OPENFGA_APP_PASSWORD}" \
            --data-urlencode 'scope=openid profile email' |
            jq -r '.access_token // empty'
    )"

    kill "${PF_PID}" 2>/dev/null || true
    wait "${PF_PID}" 2>/dev/null || true
    PF_PID=""

    [[ -n "${token}" ]] || {
        echo "failed to obtain an Authentik access token" >&2
        return 1
    }

    mkdir -p -m 700 "${CACHE_DIR}"
    chmod 700 "${CACHE_DIR}"
    (umask 077 && printf '%s\n' "${token}" >"${TOKEN_CACHE}")
}

if token_is_valid; then
    TOKEN="$(cat "${TOKEN_CACHE}")"
else
    fetch_token
    TOKEN="$(cat "${TOKEN_CACHE}")"
fi

status=0
fga --api-url "${API_URL}" --api-token "${TOKEN}" "$@" || status=$?
exit "${status}"
