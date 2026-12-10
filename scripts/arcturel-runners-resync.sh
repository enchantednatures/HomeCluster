#!/usr/bin/env bash
#
# arcturel-runners-resync.sh - repoint arcturel's runner scale sets at the
# pull-request labels their workflows request.
#
# ARC applies spec.runnerScaleSetLabels only when it creates a scale set. PR
# #1740 renamed the labels to arcturel-pr-heavy / arcturel-pr-light, but both
# scale sets already existed, so the Actions service still advertises the old
# labels and no job is ever assigned to these listeners.
#
# GitHub offers no UI or public REST way to delete a scale set, but the Actions
# service API that ARC itself calls (authenticated with the same registration
# token flow) accepts an in-place PATCH of the label list. This script uses
# that: it patches the labels on the existing scale sets and waits for them to
# reconnect, which is zero-downtime. Deleting the AutoscalingRunnerSet instead
# would also work (ARC removes the scale set, Flux recreates it), but it takes
# the pools offline and depends on a reconcile round trip.
#
# The script is idempotent: scale sets that already advertise the right label
# are left alone.
#
# It authenticates with the arcturel-github-app Secret already in the cluster,
# so no extra login is needed. It refuses to run until the arcturel-ghcr-pull
# Secret exists: advertising the new labels before the image pull works would
# only send jobs to runners that cannot start.
#
# Usage:
#   ./scripts/arcturel-runners-resync.sh [--dry-run] [--wait-for-secret SECONDS]

set -o errexit
set -o pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

namespace="${NAMESPACE:-actions-runner-system}"
organization="${ORGANIZATION:-arcturel}"
runner_group="${RUNNER_GROUP:-arcturel-ci}"
app_secret="${APP_SECRET:-arcturel-github-app}"
pull_secret="${PULL_SECRET:-arcturel-ghcr-pull}"

# "<scale set name>:<label its workflows route to>"
readonly pools="
arcturel-heavy-marrakesh:arcturel-pr-heavy
arcturel-light-marrakesh:arcturel-pr-light
"

WORKDIR="$(mktemp -d)"
chmod 700 "${WORKDIR}"
cleanup() { rm -rf "${WORKDIR}"; }
trap cleanup EXIT

log() { printf '==> %s\n' "$*"; }
die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}
usage() {
    awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "${BASH_SOURCE[0]}"
}

dry_run=false
wait_for_secret_seconds=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) dry_run=true ;;
        --wait-for-secret)
            [[ $# -ge 2 ]] || { printf 'error: --wait-for-secret needs a value\n' >&2; exit 2; }
            wait_for_secret_seconds="$2"
            shift
            ;;
        --wait-for-secret=*) wait_for_secret_seconds="${1#*=}" ;;
        -h|--help) usage; exit 0 ;;
        *)
            printf 'unknown argument: %s\n' "$1" >&2
            exit 2
            ;;
    esac
    shift
done

for cmd in kubectl curl jq openssl base64; do
    command -v "${cmd}" >/dev/null 2>&1 || die "${cmd} is required but not installed"
done

kubectl -n "${namespace}" get secret "${app_secret}" >/dev/null 2>&1 \
    || die "secret ${namespace}/${app_secret} not found"

wait_for_secret() {
    local remaining="$1"
    while ! kubectl -n "${namespace}" get secret "${pull_secret}" >/dev/null 2>&1; do
        if [[ "${remaining}" -le 0 ]]; then
            return 1
        fi
        sleep 5
        remaining=$((remaining - 5))
    done
}

if ! kubectl -n "${namespace}" get secret "${pull_secret}" >/dev/null 2>&1; then
    if [[ "${wait_for_secret_seconds}" -gt 0 ]]; then
        log "waiting up to ${wait_for_secret_seconds}s for ${namespace}/${pull_secret} to be applied"
    fi
    if ! wait_for_secret "${wait_for_secret_seconds}"; then
        die "secret ${namespace}/${pull_secret} is missing; run ./scripts/arcturel-ghcr-secret.sh,
       commit and push it, then reconcile Flux before repointing the labels"
    fi
fi

# The pull Secret must actually work, otherwise repointing the labels only
# sends jobs to runners that cannot start.
runner_image="$(kubectl -n "${namespace}" get autoscalingrunnerset arcturel-heavy-marrakesh \
    -o json | jq -r '.spec.template.spec.containers[] | select(.name == "runner") | .image')"
if [[ "${runner_image}" == ghcr.io/* ]]; then
    image_ref="${runner_image#ghcr.io/}"
    image_repo="${image_ref%%:*}"
    if [[ "${image_ref}" == *"@"* ]]; then
        image_ref="${image_ref##*@}"
    else
        image_ref="${image_ref#*:}"
    fi

    dockerconfigjson="$(kubectl -n "${namespace}" get secret "${pull_secret}" -o json \
        | jq -r '.data[".dockerconfigjson"] // empty' | base64 -d)"
    [[ -n "${dockerconfigjson}" ]] || die "secret ${namespace}/${pull_secret} has no .dockerconfigjson key"

    registry_user="$(jq -r '.auths["ghcr.io"].username // empty' <<<"${dockerconfigjson}")"
    registry_password="$(jq -r '.auths["ghcr.io"].password // empty' <<<"${dockerconfigjson}")"
    if [[ -z "${registry_password}" ]]; then
        registry_auth="$(jq -r '.auths["ghcr.io"].auth // empty' <<<"${dockerconfigjson}" | base64 -d)"
        registry_user="${registry_auth%%:*}"
        registry_password="${registry_auth#*:}"
    fi
    [[ -n "${registry_password}" ]] || die "secret ${namespace}/${pull_secret} has no ghcr.io credential"

    pull_token="$(curl -sS -u "${registry_user}:${registry_password}" \
        "https://ghcr.io/token?service=ghcr.io&scope=repository:${image_repo}:pull" \
        | jq -r '.token // empty')"
    [[ -n "${pull_token}" ]] || die "the ghcr.io credential in ${namespace}/${pull_secret} is rejected; not repointing the labels"

    manifest_status="$(curl -sS -o /dev/null -w '%{http_code}' \
        -H "Authorization: Bearer ${pull_token}" \
        -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
        "https://ghcr.io/v2/${image_repo}/manifests/${image_ref}")"
    [[ "${manifest_status}" == "200" ]] || die "the ghcr.io credential cannot read ${image_repo}@${image_ref} (HTTP ${manifest_status}); not repointing the labels"
    log "the pull Secret can read ${image_repo}"
fi

# GitHub App authentication --------------------------------------------------
app_id="$(kubectl -n "${namespace}" get secret "${app_secret}" -o jsonpath='{.data.github_app_id}' | base64 -d)"
installation_id="$(kubectl -n "${namespace}" get secret "${app_secret}" -o jsonpath='{.data.github_app_installation_id}' | base64 -d)"
kubectl -n "${namespace}" get secret "${app_secret}" \
    -o jsonpath='{.data.github_app_private_key}' | base64 -d > "${WORKDIR}/app.pem"
chmod 600 "${WORKDIR}/app.pem"

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
now="$(date +%s)"
header="$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)"
payload="$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' "$((now - 60))" "$((now + 540))" "${app_id}" | b64url)"
signing_input="${header}.${payload}"
signature="$(printf '%s' "${signing_input}" | openssl dgst -sha256 -sign "${WORKDIR}/app.pem" | b64url)"
app_jwt="${signing_input}.${signature}"

installation_token="$(curl -fsS -X POST \
    -H "Authorization: Bearer ${app_jwt}" \
    -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/app/installations/${installation_id}/access_tokens" | jq -r '.token // empty')"
[[ -n "${installation_token}" ]] || die "failed to mint a GitHub App installation token"

registration_token="$(curl -fsS -X POST \
    -H "Authorization: Bearer ${installation_token}" \
    -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/orgs/${organization}/actions/runners/registration-token" | jq -r '.token // empty')"
[[ -n "${registration_token}" ]] || die "failed to mint a runner registration token"

admin_connection="$(curl -fsS -X POST \
    -H "Authorization: RemoteAuth ${registration_token}" \
    -H 'Content-Type: application/json' \
    -d "{\"url\":\"https://github.com/${organization}\",\"runner_event\":\"register\"}" \
    https://api.github.com/actions/runner-registration)"
tenant_url="$(jq -r '.url // empty' <<<"${admin_connection}")"
admin_token="$(jq -r '.token // empty' <<<"${admin_connection}")"
[[ -n "${tenant_url}" && -n "${admin_token}" ]] || die "failed to open an Actions service admin connection"
scale_set_url="${tenant_url%/}/_apis/runtime/runnerscalesets"

group_id="$(curl -fsS \
    -H "Authorization: Bearer ${installation_token}" \
    -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/orgs/${organization}/actions/runner-groups?per_page=100" \
    | jq -r --arg name "${runner_group}" '.runner_groups[]? | select(.name == $name) | .id')"
[[ -n "${group_id}" ]] || die "runner group ${runner_group} not found in ${organization}"

get_scale_set() {
    curl -fsS -H "Authorization: Bearer ${admin_token}" \
        "${scale_set_url}?runnerGroupId=${group_id}&name=$1&api-version=6.0-preview" \
        | jq -c '.value[0] // empty'
}

# Patch the labels on each stale scale set -----------------------------------
patched=0
for pool_spec in ${pools}; do
    name="${pool_spec%%:*}"
    label="${pool_spec##*:}"
    current="$(get_scale_set "${name}")"
    if [[ -z "${current}" ]]; then
        log "${name}: not registered; ARC will create it with the current spec labels"
        continue
    fi
    if jq -e --arg label "${label}" 'any(.labels[]; .name == $label)' <<<"${current}" >/dev/null; then
        log "${name}: already advertises ${label}"
        continue
    fi

    id="$(jq -r '.id' <<<"${current}")"
    body="$(jq -c --arg label "${label}" '
        . as $scale_set
        | {
            name: $scale_set.name,
            runnerGroupId: $scale_set.runnerGroupId,
            enabled: $scale_set.enabled,
            runnerSetting: $scale_set.runnerSetting,
            labels: (
                [$scale_set.labels[] | select(.name == $scale_set.name)]
                + [{name: $label, type: "system"}]
            )
        }' <<<"${current}")"

    if ${dry_run}; then
        log "${name}: would add ${label} alongside $(jq -r '[.labels[].name] | join(", ")' <<<"${current}") (id ${id})"
        continue
    fi

    log "${name}: adding ${label} to the scale set labels"
    status="$(curl -sS -o "${WORKDIR}/patch.json" -w '%{http_code}' -X PATCH \
        -H "Authorization: Bearer ${admin_token}" \
        -H 'Content-Type: application/json' \
        -d "${body}" \
        "${scale_set_url}/${id}?api-version=6.0-preview")"
    if [[ "${status}" != "200" ]]; then
        die "${name}: patch failed (HTTP ${status}): $(head -c 300 "${WORKDIR}/patch.json").
       Fallback: kubectl -n ${namespace} delete autoscalingrunnerset ${name}, then
       flux reconcile kustomization actions-runner-runners --with-source so ARC removes
       and re-registers the scale set with the labels from the current spec"
    fi
    patched=$((patched + 1))
done

if ${dry_run} || [[ "${patched}" -eq 0 ]]; then
    exit 0
fi

# Wait for the listeners to reconnect with the new labels --------------------
log "waiting for the scale sets to reconnect"
converged=false
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36; do
    pending=0
    for pool_spec in ${pools}; do
        name="${pool_spec%%:*}"
        label="${pool_spec##*:}"
        current="$(get_scale_set "${name}")"
        if ! jq -e --arg label "${label}" \
            'any(.labels[]; .name == $label) and .status == "online"' \
            <<<"${current}" >/dev/null 2>&1; then
            pending=1
        fi
    done
    if [[ "${pending}" -eq 0 ]]; then
        converged=true
        break
    fi
    sleep 5
done
${converged} || die "the scale sets never came back online; check the listener pods in ${namespace}"

log "scale sets now advertise:"
for pool_spec in ${pools}; do
    name="${pool_spec%%:*}"
    current="$(get_scale_set "${name}")"
    printf '    %s: labels=[%s] status=%s\n' \
        "${name}" \
        "$(jq -r '[.labels[].name] | join(", ")' <<<"${current}")" \
        "$(jq -r '.status' <<<"${current}")"
done

log "done; new arcturel pull-request jobs will land on this cluster from now on"
