#!/usr/bin/env bash
#
# arcturel-runners-resync.sh - re-register arcturel's runner scale sets so they
# advertise the pull-request labels their workflows request.
#
# ARC applies spec.runnerScaleSetLabels only when it registers a scale set, and
# the Actions service silently ignores label changes on an existing one (a PATCH
# returns 200 but keeps the old labels). PR #1740 renamed the labels to
# arcturel-pr-heavy / arcturel-pr-light, so the only way to fix the two existing
# sets is to remove them and let ARC register them again.
#
# This script deletes each stale scale set through the Actions service API (the
# same credential path ARC uses) and then deletes the matching
# AutoscalingListener resource. The AutoscalingRunnerSet controller sees the
# listener is gone, notices the scale set no longer exists, and registers a new
# one from the current spec labels. The AutoscalingRunnerSet itself, and the
# Git-managed HelmRelease, are left untouched.
#
# It authenticates with the arcturel-github-app Secret already in the cluster,
# so no extra login is needed. It refuses to run until the arcturel-ghcr-pull
# Secret exists and can actually read the image: advertising the new labels
# before the image pull works would only send jobs to runners that cannot
# start. Scale sets that already advertise the right label are left alone.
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

listener_for() {
    kubectl -n "${namespace}" get autoscalinglistener -o json \
        | jq -r --arg ss "$1" '[.items[]? | select(.spec.autoscalingRunnerSetName == $ss) | .metadata.name][0] // empty'
}

# Re-register each stale scale set -------------------------------------------
stale=""
for pool_spec in ${pools}; do
    name="${pool_spec%%:*}"
    label="${pool_spec##*:}"
    current="$(get_scale_set "${name}")"
    if [[ -n "${current}" ]] && jq -e --arg label "${label}" 'any(.labels[]; .name == $label)' <<<"${current}" >/dev/null; then
        log "${name}: already advertises ${label}"
        continue
    fi

    id="$(jq -r '.id // empty' <<<"${current}")"
    if ${dry_run}; then
        if [[ -n "${id}" ]]; then
            log "${name}: would delete scale set ${id} and let ARC re-register it with ${label}"
        else
            log "${name}: not registered; ARC will create it with ${label}"
        fi
        continue
    fi

    if [[ -n "${id}" ]]; then
        log "${name}: deleting scale set ${id} (labels cannot be changed in place)"
        status="$(curl -sS -o "${WORKDIR}/delete.out" -w '%{http_code}' -X DELETE \
            -H "Authorization: Bearer ${admin_token}" \
            "${scale_set_url}/${id}?api-version=6.0-preview")"
        if [[ "${status}" != "204" && "${status}" != "404" ]]; then
            die "${name}: delete failed (HTTP ${status}): $(head -c 300 "${WORKDIR}/delete.out")"
        fi
    fi

    # ARC cannot tell a deleted scale set from a transient error (the Actions
    # service answers GET by id with 200 and a null body), so clearing the id it
    # recorded takes the create path instead of the gone-check path.
    if [[ -n "$(kubectl -n "${namespace}" get autoscalingrunnerset "${name}" \
        -o jsonpath='{.metadata.annotations.runner-scale-set-id}')" ]]; then
        log "${name}: clearing the recorded runner-scale-set-id so ARC registers a new scale set"
        kubectl -n "${namespace}" annotate "autoscalingrunnerset/${name}" \
            runner-scale-set-id- >/dev/null
    fi

    stale="${stale} ${pool_spec}"
done

if ${dry_run} || [[ -z "${stale}" ]]; then
    exit 0
fi

# Wait for ARC to register the scale sets again ------------------------------
log "waiting for ARC to register the scale sets again"
registered=false
for _ in $(seq 1 60); do
    pending=0
    for pool_spec in ${stale}; do
        name="${pool_spec%%:*}"
        label="${pool_spec##*:}"
        current="$(get_scale_set "${name}")"
        if ! jq -e --arg label "${label}" \
            'any(.labels[]; .name == $label)' <<<"${current}" >/dev/null 2>&1; then
            pending=1
        fi
    done
    if [[ "${pending}" -eq 0 ]]; then
        registered=true
        break
    fi
    sleep 5
done
${registered} || die "the scale sets were not registered in time; check the controller logs in ${namespace}"

# The listener pod bakes the scale set id in at startup, so give it a fresh pod
for pool_spec in ${stale}; do
    name="${pool_spec%%:*}"
    listener="$(listener_for "${name}")"
    if [[ -n "${listener}" ]]; then
        log "${name}: restarting ${listener} so it picks up the new scale set id"
        kubectl -n "${namespace}" delete autoscalinglistener "${listener}" --ignore-not-found >/dev/null
    fi
done

# Wait for the listeners to reconnect ----------------------------------------
log "waiting for the listeners to come back online"
converged=false
for _ in $(seq 1 60); do
    pending=0
    for pool_spec in ${stale}; do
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
${converged} || die "the listeners did not come back online in time; check the listener pods in ${namespace}"

log "scale sets now advertise:"
for pool_spec in ${pools}; do
    name="${pool_spec%%:*}"
    id="$(kubectl -n "${namespace}" get autoscalingrunnerset "${name}" \
        -o jsonpath='{.metadata.annotations.runner-scale-set-id}')"
    current="$(get_scale_set "${name}")"
    printf '    %s: id=%s labels=[%s] status=%s\n' \
        "${name}" "${id}" \
        "$(jq -r '[.labels[].name] | join(", ")' <<<"${current}")" \
        "$(jq -r '.status' <<<"${current}")"
done

log "done; new arcturel pull-request jobs will land on this cluster from now on"
