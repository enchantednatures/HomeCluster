# OpenFGA

OpenFGA authorization server backed by a dedicated CloudNative-PG cluster and
authenticated with Authentik OIDC.

## Endpoints

| Endpoint | URL |
|----------|-----|
| Tailscale HTTP API | `https://openfga.rya-bebop.ts.net` |
| In-cluster HTTP API | `http://openfga.openfga.svc.cluster.local:8080` |
| In-cluster gRPC API | `openfga.openfga.svc.cluster.local:8081` |
| Metrics | `http://openfga.openfga.svc.cluster.local:2112/metrics` |

The built-in playground is disabled. It is deprecated, only works on
`localhost`, and does not support OIDC. The official OpenFGA project does not
ship a dashboard; use the [fga CLI](https://github.com/openfga/cli) or the
[VS Code extension](https://github.com/openfga/vscode-ext).

## CLI

`scripts/fga-openfga.sh` wraps the `fga` CLI: it reads the app password from the
SOPS blueprint, obtains a short-lived Authentik token through a temporary
port-forward to Authentik, and passes it to the CLI.

```sh
./scripts/fga-openfga.sh store list
./scripts/fga-openfga.sh store create --name demo
./scripts/fga-openfga.sh model write --store-id <id> --file model.fga
```

It uses the Tailscale API URL by default. Override `FGA_API_URL`,
`OPENFGA_AUTH_DOMAIN`, or `OPENFGA_APP_PASSWORD` when needed. The public
Authentik token endpoint is not used because it adds the Cloudflare tunnel and
Istio gateway to the token path.

The access token is cached in `${XDG_CACHE_HOME:-$HOME/.cache}/openfga/token`
(mode `0600`) and reused until 60 seconds before expiry. The first call in a
token lifetime performs the port-forward and token exchange; later calls go
straight to OpenFGA. Delete that file to force a refresh.

## Authentication

OpenFGA validates Authentik access tokens.

- Issuer: `https://auth.${SECRET_DOMAIN}/application/o/openfga/`
- Audience: `openfga`
- Authentik provider/application: `openfga`
- Machine-to-machine service account: `openfga-service`
- App-password token: `openfga-service-token`

The app password is stored in the SOPS-encrypted Authentik blueprint
`kubernetes/core/authentik/authentik/app/blueprint-openfga.sops.yaml`.

The wrapper above is the easiest way to get a token from a workstation. To do
it manually from inside the cluster:

```sh
APP_PASSWORD="$(sops -d kubernetes/core/authentik/authentik/app/blueprint-openfga.sops.yaml \
  | yq -r '.stringData."openfga.yaml"' \
  | yq -r '.entries[] | select(.model == "authentik_core.token") | .attrs.key')"

TOKEN="$(curl -sS -X POST 'http://authentik-server.authentik.svc.cluster.local/application/o/token/' \
  -H 'Host: auth.${SECRET_DOMAIN}' \
  -H 'X-Forwarded-Proto: https' \
  -H 'Content-Type: application/x-www-form-urlencoded' \
  --data-urlencode 'grant_type=client_credentials' \
  --data-urlencode 'client_id=openfga' \
  --data-urlencode 'username=openfga-service' \
  --data-urlencode "password=${APP_PASSWORD}" \
  --data-urlencode 'scope=openid profile email' \
  | jq -r '.access_token')"

curl -sS -H "Authorization: Bearer ${TOKEN}" https://openfga.rya-bebop.ts.net/stores
```

The token is a shared machine credential. OpenFGA validates only the issuer and
audience, so any holder of a token for this audience has full access to every
store and authorization model. Rotate the app password by updating the token
`key` in the blueprint and re-encrypting it with `make sops-encrypt`.

## Database and backups

- CloudNative-PG cluster `openfga-db`, three instances on `ceph-block-ssd`
- Database `openfga`, managed role `openfga`
- Hourly `ScheduledBackup` to `rustfs-store` via the Barman Cloud plugin

The database credentials live in the SOPS-encrypted
`openfga-db-user.sops.yaml` secret. The `uri` key is credential-free; the chart
receives `username` and `password` from the same secret.

## Verification

```sh
flux get kustomizations -A | grep openfga
flux get helmreleases -A | grep openfga
kubectl -n openfga get cluster,pods,jobs,ingress
kubectl -n openfga logs job/openfga-migrate
```
