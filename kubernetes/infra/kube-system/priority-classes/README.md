# Priority Classes

Git-managed scheduling priorities for the cluster.

| Name | Value | Global default | Intended for |
| --- | --- | --- | --- |
| `home-critical` | `10000000` | No | Stateful/user-facing workloads such as CloudNativePG databases |
| `home-standard` | `2000000` | Yes | Default for pods that do not specify a class |
| `actions-runner-high-priority` | `1000000` | No | Self-hosted GitHub Actions runners |

## Behavior

- `home-standard` is the cluster default so ordinary workloads are scheduled ahead of CI
  runners, which previously sat above all unclassified pods.
- `home-critical` preempts standard and runner pods when a node is lost and capacity is
  tight. It is set on all CloudNativePG `Cluster` resources.
- All classes use `preemptionPolicy: PreemptLowerPriority`.

## Operations

A `PriorityClass` `value` is immutable. Apply changes through Git/Flux and verify with:

```bash
kubectl get priorityclass
kubectl get pods -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,PRIORITY:.spec.priorityClassName' | grep home-critical
```

Location: `kubernetes/infra/kube-system/priority-classes/app/priorityclasses.yaml`
