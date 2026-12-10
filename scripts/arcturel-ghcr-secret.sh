#!/usr/bin/env bash
#
# arcturel-ghcr-secret.sh - write the SOPS-encrypted GHCR pull Secret used by
# arcturel's runner scale sets.
#
# The arcturel pools run the private image ghcr.io/arcturel/actions-runner and
# declare imagePullSecrets: [arcturel-ghcr-pull], but no such Secret exists in
# the repository, so pods cannot pull the image. This script asks for a
# read-only GHCR credential, checks it against the registry, and writes
# kubernetes/apps/actions-runner-system/runners/app/arcturel-ghcr-pull.sops.yaml
# encrypted with SOPS. It also registers the file in the app kustomization.
#
# Plaintext is only written to a 0700 temporary directory that is removed on
# exit; only the SOPS ciphertext is left in the repository.
#
# Usage:
#   ./scripts/arcturel-ghcr-secret.sh
#   GHCR_USER=<user> GHCR_TOKEN=<pat> ./scripts/arcturel-ghcr-secret.sh
#
# The token only needs `read:packages` on arcturel/actions-runner.

set -o errexit
set -o pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly APP_DIR="${REPO_ROOT}/kubernetes/apps/actions-runner-system/runners/app"
readonly SECRET_FILE="${APP_DIR}/arcturel-ghcr-pull.sops.yaml"
readonly KUSTOMIZATION_FILE="${APP_DIR}/kustomization.yaml"
readonly REGISTRY="ghcr.io"
readonly IMAGE_REPO="arcturel/actions-runner"
readonly IMAGE_DIGEST="sha256:ecb2625bbbb4e682825e538c1bf66faf88b93e506f13c5fb3a56480305f900f0"

WORKDIR="$(mktemp -d)"
chmod 700 "${WORKDIR}"
cleanup() { rm -rf "${WORKDIR}"; }
trap cleanup EXIT

log() { printf '==> %s\n' "$*"; }
die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

for cmd in curl jq sops base64; do
    command -v "${cmd}" >/dev/null 2>&1 || die "${cmd} is required but not installed"
done

[[ -f "${KUSTOMIZATION_FILE}" ]] || die "not found: ${KUSTOMIZATION_FILE}"

# Credentials ---------------------------------------------------------------
ghcr_user="${GHCR_USER:-}"
ghcr_token="${GHCR_TOKEN:-}"
if [[ -z "${ghcr_user}" ]]; then
    read -r -p "GHCR username: " ghcr_user
fi
if [[ -z "${ghcr_token}" ]]; then
    read -r -s -p "GHCR token (read:packages): " ghcr_token
    printf '\n'
fi
[[ -n "${ghcr_user}" && -n "${ghcr_token}" ]] || die "username and token are both required"

# Verify against the registry ------------------------------------------------
log "checking the credential against ${REGISTRY}"
token_response="$(curl -sS -u "${ghcr_user}:${ghcr_token}" \
    "https://${REGISTRY}/token?service=${REGISTRY}&scope=repository:${IMAGE_REPO}:pull" || true)"
pull_token="$(jq -r '.token // empty' <<<"${token_response}" 2>/dev/null || true)"
if [[ -z "${pull_token}" ]]; then
    die "${REGISTRY} rejected the credential for user ${ghcr_user}"
fi

manifest_status="$(curl -sS -o /dev/null -w '%{http_code}' \
    -H "Authorization: Bearer ${pull_token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "https://${REGISTRY}/v2/${IMAGE_REPO}/manifests/${IMAGE_DIGEST}")"
if [[ "${manifest_status}" != "200" ]]; then
    die "the credential cannot read ${IMAGE_REPO}@${IMAGE_DIGEST} (HTTP ${manifest_status})"
fi
log "credential can read ${IMAGE_REPO}"

# Build the Secret -----------------------------------------------------------
auth="$(printf '%s:%s' "${ghcr_user}" "${ghcr_token}" | base64 | tr -d '\n')"
dockerconfigjson="$(jq -cn --arg u "${ghcr_user}" --arg p "${ghcr_token}" --arg a "${auth}" \
    '{auths:{("ghcr.io"):{username:$u,password:$p,auth:$a}}}')"

cat > "${WORKDIR}/secret.yaml" <<EOF
---
# yaml-language-server: \$schema=https://kubernetes-schemas.pages.dev/v1/secret.json
apiVersion: v1
kind: Secret
metadata:
  name: arcturel-ghcr-pull
  namespace: actions-runner-system
  labels:
    app.kubernetes.io/name: arcturel-ghcr-pull
type: kubernetes.io/dockerconfigjson
data:
  .dockerconfigjson: $(printf '%s' "${dockerconfigjson}" | base64 | tr -d '\n')
EOF

log "encrypting with SOPS"
sops --config "${REPO_ROOT}/.sops.yaml" \
    --encrypt --input-type yaml --output-type yaml \
    --filename-override "${SECRET_FILE}" \
    "${WORKDIR}/secret.yaml" > "${WORKDIR}/secret.sops.yaml"
mv "${WORKDIR}/secret.sops.yaml" "${SECRET_FILE}"
chmod 644 "${SECRET_FILE}"

# Verify the result ----------------------------------------------------------
if grep -qF -- "${ghcr_token}" "${SECRET_FILE}"; then
    rm -f "${SECRET_FILE}"
    die "plaintext token leaked into ${SECRET_FILE}; file removed"
fi
grep -q 'ENC\[AES256_GCM' "${SECRET_FILE}" \
    || die "${SECRET_FILE} does not look encrypted"
if ! sops --config "${REPO_ROOT}/.sops.yaml" --decrypt "${SECRET_FILE}" \
    | grep -Eq '^[[:space:]]*\.dockerconfigjson:'; then
    die "could not decrypt ${SECRET_FILE} to verify it (is the age key available?)"
fi

# Register the file in the app kustomization ---------------------------------
entry="  - ./arcturel-ghcr-pull.sops.yaml"
if ! grep -qxF -- "${entry}" "${KUSTOMIZATION_FILE}"; then
    awk -v entry="${entry}" '
        { lines[NR] = $0; if ($0 ~ /^  - /) last = NR }
        END {
            for (i = 1; i <= NR; i++) {
                print lines[i]
                if (i == last) print entry
            }
        }
    ' "${KUSTOMIZATION_FILE}" > "${WORKDIR}/kustomization.yaml"
    mv "${WORKDIR}/kustomization.yaml" "${KUSTOMIZATION_FILE}"
    log "added ${entry#  - } to ${KUSTOMIZATION_FILE#"${REPO_ROOT}/"}"
fi

log "wrote ${SECRET_FILE#"${REPO_ROOT}/"}"

# Optional: commit, push, reconcile and repoint the scale set labels ----------
apply="${APPLY:-0}"
if [[ "${apply}" != "1" && -t 0 ]]; then
    read -r -p "Commit, push, reconcile and repoint the scale set labels now? [y/N] " answer
    case "${answer}" in
        y|Y|yes|YES) apply=1 ;;
    esac
fi
if [[ "${apply}" != "1" ]]; then
    log "next steps:"
    printf '    git add %s %s\n' \
        "${SECRET_FILE#"${REPO_ROOT}/"}" "${KUSTOMIZATION_FILE#"${REPO_ROOT}/"}"
    printf '    git commit -m "feat(actions-runner): add arcturel ghcr pull secret"\n'
    printf '    git push\n'
    printf '    make flux-reconcile\n'
    printf '    make arcturel-runners-resync   # repoint the stale scale set labels\n'
    exit 0
fi

command -v git >/dev/null 2>&1 || die "git is required for --apply"

if ! git -C "${REPO_ROOT}" fetch --quiet origin; then
    die "could not fetch from origin; the Secret is written but not committed"
fi
upstream="$(git -C "${REPO_ROOT}" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)"
if [[ -n "${upstream}" ]]; then
    behind="$(git -C "${REPO_ROOT}" rev-list --count "HEAD..${upstream}")"
    if [[ "${behind}" -gt 0 ]]; then
        log "rebasing onto ${upstream} (${behind} commit(s) behind)"
        if ! git -C "${REPO_ROOT}" -c rebase.autoStash=true pull --rebase --autostash; then
            die "could not rebase onto ${upstream}; the Secret is written but not committed.
       Resolve by hand, then commit, push, reconcile Flux and run
       ./scripts/arcturel-runners-resync.sh"
        fi
    fi
fi

log "committing the encrypted Secret"
git -C "${REPO_ROOT}" add -- "${SECRET_FILE}" "${KUSTOMIZATION_FILE}"
git -C "${REPO_ROOT}" commit -m "feat(actions-runner): add arcturel ghcr pull secret" \
    -- "${SECRET_FILE}" "${KUSTOMIZATION_FILE}"

log "pushing"
git -C "${REPO_ROOT}" push

log "reconciling Flux"
if command -v flux >/dev/null 2>&1; then
    flux reconcile kustomization actions-runner-runners --with-source
else
    stamp="$(date +%s)"
    kubectl -n flux-system annotate gitrepository/flux-system \
        "reconcile.fluxcd.io/requestedAt=${stamp}" --overwrite >/dev/null
    kubectl -n flux-system annotate kustomization/actions-runner-runners \
        "reconcile.fluxcd.io/requestedAt=${stamp}" --overwrite >/dev/null
fi

"${SCRIPT_DIR}/arcturel-runners-resync.sh" --wait-for-secret 300
