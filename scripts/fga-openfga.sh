#!/usr/bin/env bash
#
# Run the OpenFGA CLI with a short-lived Authentik access token.
#
# Usage:
#   ./scripts/fga-openfga.sh store list
#   ./scripts/fga-openfga.sh store create --name demo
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

for binary in fga kubectl curl jq; do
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

# Pick an ephemeral local port for the Authentik port-forward.
AUTH_PORT="$(
    python3 - <<'PY'
import socket

with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    print(sock.getsockname()[1])
PY
)"

kubectl -n authentik port-forward svc/authentik-server "${AUTH_PORT}:80" >/dev/null 2>&1 &
PF_PID=$!
cleanup() {
    kill "${PF_PID}" 2>/dev/null || true
    wait "${PF_PID}" 2>/dev/null || true
}
trap cleanup EXIT

for _ in $(seq 1 30); do
    if curl -fsS -o /dev/null -H "Host: auth.${OPENFGA_AUTH_DOMAIN}" \
        "http://127.0.0.1:${AUTH_PORT}/-/health/live/" 2>/dev/null; then
        break
    fi
    sleep 1
done

TOKEN="$(
    curl -fsS -X POST "http://127.0.0.1:${AUTH_PORT}/application/o/token/" \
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
[[ -n "${TOKEN}" ]] || {
    echo "failed to obtain an Authentik access token" >&2
    exit 1
}

status=0
fga --api-url "${API_URL}" --api-token "${TOKEN}" "$@" || status=$?
exit "${status}"
