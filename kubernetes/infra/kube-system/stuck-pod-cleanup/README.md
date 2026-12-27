# Stuck Pod Cleanup

`kubectl` CronJob in `kube-system` that force-deletes pods stuck in `Terminating` on nodes
whose kubelet has been unreachable long enough to be considered gone.

## Schedule

- Runs every 10 minutes (`concurrencyPolicy: Forbid`).
- Uses `alpine/kubectl` with a dedicated `stuck-pod-cleanup` ServiceAccount and least-privilege
  ClusterRole.

## Safety Rules

For each pod with a `deletionTimestamp`:

1. Skip if the node's `Ready` condition is still `True`.
2. Skip if the node's `Ready` `lastHeartbeatTime` is newer than `GRACE_SECONDS` (default `900`).
3. Skip DaemonSet-owned pods.
4. Skip pods with any `hostPath` volume, protecting node-bound workloads such as Ceph OSDs
   and CSI plugins.

Only remaining `Terminating` pods are force-deleted (`--force --grace-period=0`), which lets
StatefulSet/CloudNativePG controllers recreate their ordinals.

## Verification

```bash
kubectl -n kube-system get cronjob stuck-pod-cleanup
kubectl -n kube-system get jobs -l app.kubernetes.io/name=stuck-pod-cleanup
kubectl -n kube-system logs job/<latest-job> | grep -E 'Force deleting|Skipping'
```

Location: `kubernetes/infra/kube-system/stuck-pod-cleanup/app/cronjob.yaml`
