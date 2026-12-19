# gateway-1 NVIDIA GPU and Ollama

`gateway-1` is the bare-metal gaming desktop. Its RTX 3080 was previously
passed through to the `rusalka` KubeVirt workstation, which has been removed.
It now runs on the host and serves the `ollama` workload in Kubernetes; it is
also used by the Windows 11 golden image that boots from Ceph over iSCSI (see
`docs/gateway-1-windows.md`).

## Current layout

| Item | Value |
| --- | --- |
| Node | `gateway-1` |
| GPU | NVIDIA GeForce RTX 3080, 10 GB, PCI `0000:07:00.0` |
| Talos extensions | `nvidia-open-gpu-kernel-modules-lts` 580.178.04-v1.13.9, `nvidia-container-toolkit-lts` 580.178.04-v1.19.1 |
| GPU operator | `gpu-operator` v26.7.2, driver/toolkit disabled |
| Ollama | `ollama/ollama:0.40.16`, one replica, pinned to `gateway-1` |
| Model volume | `ollama-models`, `ceph-block-ssd`, 80 GiB |
| Model | `gemma3:12b`, 100% GPU, 8192 context |
| Tandoor provider | `Ollama Gemma 3 12B`, `openai/gemma3:12b` |

## Boot menu

`gateway-1` is still safelisted in the netboot proxyDHCP, so its MAC script shows
a menu instead of chaining straight to the Talos installer:

- **Talos v1.13.9 (network)** — the default after 30 seconds.
- **Windows (local disk)** — uses iPXE `sanboot` to boot
  `\EFI\Microsoft\Boot\bootmgfw.efi` from the disk containing the Windows Boot
  Manager. Windows is installed on `nvme0n1`; Talos is on `nvme2n1`.

The menu lives in
`kubernetes/apps/netboot/netbootxyz/app/configmap.yaml` under
`MAC-e89c252a405e.ipxe`. Change `--default talos` to `--default windows` if an
unattended boot should go to Windows instead. The other cluster nodes keep
their direct Talos chain scripts.

## Talos image

The node boots a custom Image Factory installer containing the previous
extensions plus the NVIDIA LTS modules:

```text
factory.talos.dev/metal-installer/4ebcabb2d7f801a86eb96539ad46973e1144408650e7b3c3649cc6e59a8cb5a5:v1.13.9
```

The machine configuration is not stored in this repository. The applied
changes were:

```yaml
machine:
  install:
    image: factory.talos.dev/metal-installer/4ebcabb2d7f801a86eb96539ad46973e1144408650e7b3c3649cc6e59a8cb5a5:v1.13.9
  kernel:
    modules:
      - name: nvidia
      - name: nvidia_uvm
      - name: nvidia_drm
      - name: nvidia_modeset
---
apiVersion: v1alpha1
kind: PCIDriverRebindConfig
name: "0000:07:00.0"
$patch: delete
---
apiVersion: v1alpha1
kind: PCIDriverRebindConfig
name: "0000:07:00.1"
$patch: delete
```

Then upgrade the node:

```sh
talosctl -n 192.168.1.46 patch mc --patch @gateway-1-nvidia.patch.yaml --mode no-reboot
talosctl -n 192.168.1.46 upgrade \
  --image factory.talos.dev/metal-installer/4ebcabb2d7f801a86eb96539ad46973e1144408650e7b3c3649cc6e59a8cb5a5:v1.13.9
```

Verify:

```sh
talosctl -n 192.168.1.46 get extensions
talosctl -n 192.168.1.46 get modules
talosctl -n 192.168.1.46 read /proc/driver/nvidia/version
```

## Why the GPU operator has driver/toolkit disabled

Talos supplies the NVIDIA kernel modules, userspace libraries, containerd CDI
configuration, and the `nvidia` runtime classes. The operator's toolkit
container tries to write `/etc/containerd/conf.d`, which is read-only on
Talos, so only its device plugin, feature discovery, validator, and DCGM
exporter are used.

Two Talos-specific workarounds are required:

- The validator only searches `/usr/bin`, `/usr/sbin`, `/bin`, `/sbin`, and
  `/opt/bin` for `nvidia-smi`. The Talos extension installs it in
  `/usr/local/bin`, so the `nvidia-smi-host-shim` DaemonSet symlinks it into
  `/opt/bin`.
- The same shim creates `/run/nvidia/validations/toolkit-ready`, which the
  device plugin and validator normally expect the toolkit container to write.

Both are in `kubernetes/operators/nvidia-gpu-operator/app/daemonset.yaml`.

## Operating Ollama

```sh
kubectl -n ollama get pods
kubectl -n ollama exec deploy/ollama -- ollama list
kubectl -n ollama exec deploy/ollama -- ollama ps
kubectl -n ollama exec deploy/ollama -- nvidia-smi
```

Pull another model:

```sh
kubectl -n ollama exec deploy/ollama -- ollama pull <model>
```

The model store is a Ceph RBD volume, so the pod is pinned to `gateway-1` and
uses `strategy: Recreate`.

## Tandoor

Tandoor reaches the OpenAI-compatible endpoint at:

```text
http://ollama.ollama.svc.cluster.local:11434/v1
```

The custom URL is whitelisted through `AI_ALLOWED_URLS` in the Tandoor
HelmRelease. A global AI provider named `Ollama Gemma 3 12B` is configured with
model `openai/gemma3:12b` and API key `ollama`. `GUNICORN_TIMEOUT` is raised to
180 seconds because AI calls are synchronous.

Image/PDF recipe import was tested end-to-end and parsed ingredients correctly.
The text-only import prompt is less explicit; Gemma 3 12B may return
`recipeIngredient` as structured objects, which Tandoor does not parse into
ingredients. Prefer the image/PDF import path for text recipes, or use a model
that emits ingredient strings for the text import.

## Former rusalka passthrough

The original GPU/USB-passthrough `rusalka` workstation, its DataVolumes,
Tailscale service, cloud-init secret, and VFIO dock binder were removed.
`gateway-1` no longer exposes the Samsung 970 or USB controllers as KubeVirt
host devices. A new HA `rusalka` Arch VM (no GPU passthrough) now lives in the
`vms` namespace and prefers the `titan` node; see
`kubernetes/apps/vms/README.md`.

## Known issue

`gateway-1` has a history of `NodeNotReady` events and kubelet/apid restarts.
The Ollama pod is correctly running on the GPU, but node-level instability
will interrupt inference until the underlying hardware or Talos issue is
fixed.
