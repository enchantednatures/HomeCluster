# Virtual Machines

KubeVirt workloads in the `vms` namespace.

## rusalka

HA Arch Linux VM managed in `kubernetes/apps/vms/rusalka/`:

- 8 vCPU, 16 GiB RAM, 240 GiB root disk
- Disk on `ceph-nvme-block` using `ReadWriteMany` + `volumeMode: Block` so
  KubeVirt can live-migrate it
- Prefers `titan`; falls back to other schedulable nodes if needed
- Joins the tailnet as `rusalka` via cloud-init (Tailscale runs inside the guest)
- `runStrategy: Always` and `evictionStrategy: LiveMigrate`; KubeVirt creates a
  PDB and live-migrates on node drain, and restarts on another node after
  unplanned node failure

The cloud-init secret is SOPS-encrypted and contains the guest SSH keys and
the single-use Tailscale auth key used for first-boot enrollment.
