# Node Health Check Configuration

This directory contains NodeHealthCheck configurations for different node types in the cluster.

## Node Types

### 1. Proxmox VMs (retired 2026-12-18 — ctrl-01, work-00..03 removed from cluster)
- **Selector**: `topology.kubernetes.io/zone: pve` (no matching nodes remain)
- **Health Check**: nodehealthcheck-proxmox.yaml
- **Remediation**:
  - Order 1: Self-node remediation (watchdog-based)
  - Order 2: Proxmox API fencing (via fence_proxmox agent)
- **Threshold**: 5 minutes unhealthy before remediation

### 2. Bare Metal (melusine, noxx, tower)
- **Selector**: `medik8s.io/baremetal: "true"`
- **Health Check**: nodehealthcheck-baremetal.yaml
- **Remediation**:
  - Order 1: Self-node remediation (watchdog-based)
  - Order 2: IPMI fencing (via fence_ipmilan agent)
- **Threshold**: 5 minutes unhealthy before remediation
- **Quorum guard**: `minHealthy: 51%` (blocks remediation if too few bare-metal nodes are healthy)

### 3. UnRAID Worker (unraid-worker)
- **Selector**: `kubernetes.io/hostname: unraid-worker`
- **Health Check**: nodehealthcheck-unraid.yaml
- **Remediation**:
  - Order 1: Self-node remediation only (longer timeout due to VM nature)
- **Threshold**: 10 minutes unhealthy before remediation

### 4. Titan (titan)
- **Selector**: `kubernetes.io/hostname: titan`
- **Health Check**: nodehealthcheck-titan.yaml
- **Remediation**: Self-node remediation only (no IPMI/Proxmox fencing; power cycle via the Home Assistant smart plug manually if SNR cannot recover it)
- **Threshold**: 5 minutes unhealthy before remediation

## Node Labeling Requirements

Ensure nodes are labeled correctly for the health checks to work:

```bash
# Proxmox VMs (retired — no pve nodes remain)

# Bare Metal (melusine, noxx) - labels are Git-managed in kubernetes/infra/nodes/config/
kubectl label node melusine topology.kubernetes.io/zone=external --overwrite
kubectl label node melusine node.kubernetes.io/instance-type=external --overwrite
kubectl label node melusine medik8s.io/baremetal=true --overwrite
kubectl label node noxx topology.kubernetes.io/zone=external --overwrite
kubectl label node noxx node.kubernetes.io/instance-type=external --overwrite
kubectl label node noxx medik8s.io/baremetal=true --overwrite

# UnRAID Worker - already labeled by hostname
```

## Credentials Required

### IPMI Credentials (for bare metal)
Stored per node in `medik8s-system`:
- `melusine-ipmi-credentials` for melusine
- `noxx-ipmi-credentials` for noxx
- `ipmi-credentials-shared` is the legacy shared fallback

### Proxmox Credentials (for VMs)
Stored in: `proxmox-fence-credentials.sops.yaml`
- api-password: Proxmox API token or password

## How It Works

1. **NodeHealthCheck** monitors nodes matching the selector
2. When a node is unhealthy for the specified duration, it creates a remediation CR
3. **SelfNodeRemediation** agent on the node attempts to reboot using watchdog
4. If that fails, **FenceAgentsRemediation** uses the appropriate fencing agent:
   - Proxmox VMs: fence_proxmox API call
   - Bare metal: fence_ipmilan IPMI command
   - UnRAID: Self-node only (manual intervention recommended)

## Monitoring

Check remediation status:
```bash
# View node health checks
kubectl get nodehealthcheck -n medik8s-system

# View active remediations
kubectl get selfnoderemediation -n medik8s-system
kubectl get fenceagentsremediation -n medik8s-system

# Check events
kubectl get events -n medik8s-system --sort-by='.lastTimestamp'
```

## Alerts

Set up alerts for:
- Nodes in NotReady state for > 5 minutes
- Failed remediations
- Multiple nodes becoming unhealthy simultaneously (split-brain scenario)
