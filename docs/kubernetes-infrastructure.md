# Kubernetes Infrastructure

## Table of Contents

- [Overview](#overview)
- [Infrastructure Components](#infrastructure-components)
- [Core System Services](#core-system-services)
- [Service Mesh](#service-mesh)
- [Monitoring Stack](#monitoring-stack)
- [Storage](#storage)
- [Networking](#networking)
- [Security](#security)

## Overview

The Kubernetes infrastructure layer provides the foundational services and components that enable the platform to operate reliably. This includes networking, storage, monitoring, service mesh, and core system services.

The infrastructure is organized into several key namespaces:
- `kube-system`: Core Kubernetes services
- `istio-system`: Service mesh components
- `monitoring`: Observability stack
- `openebs-system`: Local persistent volume storage
- `rook-ceph` (via operators): Distributed block/object storage
- `cert-manager`: TLS certificate management
- `networking`: DNS, tunnels, and connectivity
- `kyverno-system`: Policy enforcement

## Infrastructure Components

```mermaid
graph TB
    subgraph "Infrastructure Layer"
        subgraph "kube-system"
            CILIUM[Cilium CNI]
            COREDNS[CoreDNS]
            METRICS[Metrics Server]
            RELOADER[Reloader]
            SPEGEL[Spegel Registry]
        end

        subgraph "istio-system"
            ISTIO_BASE[Istio Base]
            ISTIOD[Istio Control Plane]
            CNI[Istio CNI]
            ZTUNNEL[Ztunnel]
        end

        subgraph "monitoring"
            PROMETHEUS[Prometheus Stack]
            GRAFANA[Grafana]
            LOKI[Loki Stack]
            TEMPO[Tempo]
            PROMTAIL[Promtail]
        end

        subgraph "openebs-system"
            OPENEBS[OpenEBS]
        end
    end

    CILIUM --> ISTIO_BASE
    COREDNS --> METRICS
    PROMETHEUS --> GRAFANA
    LOKI --> PROMTAIL
    GRAFANA --> TEMPO
```

## Core System Services

### Cilium CNI
**Location**: `kubernetes/infra/kube-system/cilium/`

Cilium provides advanced networking and security capabilities using eBPF technology.

**Key Features**:
- eBPF-based networking
- Network policies and security
- Load balancing
- Service mesh integration
- L2 announcements for LoadBalancer services

**Configuration**:
```yaml
# Key Cilium features enabled
features:
  - hubble (network observability)
  - l2announcements (LoadBalancer support)
  - gatewayAPI (Gateway API support)
  - envoyConfig (Envoy proxy configuration)
```

### CoreDNS
**Location**: `kubernetes/infra/kube-system/coredns/`

Provides DNS resolution within the cluster with custom configurations for home lab environments.

### Metrics Server
**Location**: `kubernetes/infra/kube-system/metrics-server/`

Collects resource metrics from kubelets for horizontal pod autoscaling and resource monitoring.

### Reloader
**Location**: `kubernetes/infra/kube-system/reloader/`

Automatically restarts pods when ConfigMaps or Secrets are updated, ensuring applications pick up configuration changes.

### Spegel
**Location**: `kubernetes/infra/kube-system/spegel/`

Distributed container image registry that caches images across cluster nodes for improved performance and reduced external bandwidth usage.

### Priority Classes
**Location**: `kubernetes/infra/kube-system/priority-classes/`

Manages cluster scheduling priority via GitOps. `home-standard` (`2000000`) is the default, `actions-runner-high-priority` (`1000000`) sits below it for CI runners, and `home-critical` (`10000000`) protects stateful workloads such as CloudNativePG databases.

See `kubernetes/infra/kube-system/priority-classes/README.md`.

### Stuck Pod Cleanup
**Location**: `kubernetes/infra/kube-system/stuck-pod-cleanup/`

CronJob (every 10 minutes) that force-deletes pods stuck in `Terminating` on nodes whose kubelet heartbeat has been stale for over 15 minutes. Skips DaemonSet-owned pods and pods using `hostPath` volumes so node-bound workloads (Ceph OSDs, CSI plugins) are not disrupted.

See `kubernetes/infra/kube-system/stuck-pod-cleanup/README.md`.

## Service Mesh

### Istio Architecture (Ambient Mode)
```mermaid
graph TB
    subgraph "Istio Ambient Mesh"
        subgraph "Control Plane"
            ISTIOD[Istiod<br/>Configuration & Certificates]
        end

        subgraph "Data Plane (Ambient)"
            ZTUNNEL1[Ztunnel<br/>Node 1]
            ZTUNNEL2[Ztunnel<br/>Node 2]
            ZTUNNEL3[Ztunnel<br/>Node 3]
        end

        subgraph "Infrastructure"
            CNI[Istio CNI<br/>Pod Network Setup]
            KIALI[Kiali<br/>Mesh Observability]
        end
    end

    ISTIOD --> ZTUNNEL1
    ISTIOD --> ZTUNNEL2
    ISTIOD --> ZTUNNEL3
    CNI --> ZTUNNEL1
    CNI --> ZTUNNEL2
    CNI --> ZTUNNEL3
```

> **Note**: Ambient mode eliminates the need for sidecar proxies. Ztunnel runs as a DaemonSet on each node and handles Layer 4 traffic (mTLS, authorization).

### Istio Base
**Location**: `kubernetes/infra/istio-system/base/`

Provides the foundational CRDs and base configuration for Istio.

### Istio Control Plane (Istiod)
**Location**: `kubernetes/infra/istio-system/istiod/`

The unified control plane that handles:
- Service discovery
- Configuration distribution
- Certificate management
- Policy enforcement

**Security Configuration**:
- Peer authentication policies
- Authorization policies
- mTLS enforcement

### Istio CNI
**Location**: `kubernetes/infra/istio-system/cni/`

Replaces the init container approach for setting up pod networking, providing better security and performance.

### Ztunnel (Ambient Mesh)
**Location**: `kubernetes/infra/istio-system/ztunnel/`

Enables ambient mesh capabilities -- a DaemonSet on each node that handles Layer 4 traffic (mTLS, authorization) without requiring sidecar proxies in application pods.

## Monitoring Stack

### Prometheus Stack Architecture
```mermaid
graph TB
    subgraph "Monitoring Architecture"
        subgraph "Metrics Collection"
            PROMETHEUS[Prometheus Server]
            NODE_EXP[Node Exporter]
            KUBE_STATE[Kube State Metrics]
            SCRAPE[Custom Scrape Configs]
        end

        subgraph "Visualization"
            GRAFANA[Grafana]
            DASHBOARDS[Custom Dashboards]
        end

        subgraph "Logging"
            LOKI[Loki]
            PROMTAIL[Promtail]
        end

        subgraph "Tracing"
            TEMPO[Tempo]
            JAEGER[Jaeger UI]
        end
    end

    NODE_EXP --> PROMETHEUS
    KUBE_STATE --> PROMETHEUS
    SCRAPE --> PROMETHEUS
    PROMETHEUS --> GRAFANA
    GRAFANA --> DASHBOARDS
    PROMTAIL --> LOKI
    LOKI --> GRAFANA
    TEMPO --> GRAFANA
```

### Kube-Prometheus-Stack
**Location**: `kubernetes/infra/monitoring/kube-prometheus-stack/`

Comprehensive monitoring solution including:
- Prometheus server
- Alertmanager
- Grafana
- Various exporters
- Pre-configured dashboards and alerts

**Key Features**:
- Istio integration for service mesh metrics
- Custom scrape configurations
- Virtual services for external access
- Alert rules for cluster health

### Grafana
**Location**: `kubernetes/infra/monitoring/grafana/`

Visualization platform with:
- OAuth integration via Authentik
- Custom dashboards
- Multi-datasource support (Prometheus, Loki, Tempo)
- Webhook notifications

### Loki Stack
**Location**: `kubernetes/infra/monitoring/loki-stack/`

Log aggregation system that:
- Collects logs from all cluster components
- Integrates with Grafana for log visualization
- Provides efficient log storage and querying

### Tempo
**Location**: `kubernetes/infra/monitoring/tempo/`

Distributed tracing backend that:
- Collects traces from Istio and applications
- Integrates with Grafana for trace visualization
- Uses DragonflyDB for caching

### Promtail
**Location**: `kubernetes/infra/monitoring/promtail/`

Log collection agent that ships logs to Loki from all cluster nodes.

## Storage

### Rook-Ceph
**Location**: `kubernetes/operators/rook-ceph/`

Distributed storage solution providing block and object storage across the cluster:

**Storage Types**:
- **Block Storage (RBD)**: Replicated block devices for stateful workloads
- **Object Storage**: S3-compatible object store
- **CephFS**: Shared filesystem for multi-pod access

**Features**:
- NVMe-optimized OSD configuration
- Automatic self-healing and rebalancing
- Erasure coding support
- Prometheus metrics integration
- Snapshot and backup support

**Key Paths**:
- `kubernetes/operators/rook-ceph/operator/` -- Rook operator
- `kubernetes/operators/rook-ceph/cluster/` -- Ceph cluster configuration

```mermaid
graph TB
    subgraph "Storage Architecture"
        subgraph "Rook-Ceph (Distributed)"
            OPERATOR[Rook Operator]
            OSD1[OSD - NVMe 1]
            OSD2[OSD - NVMe 2]
            OSD3[OSD - NVMe 3]
            MON[Ceph Monitors]
            MGR[Ceph Manager]
            RBD[RBD Block Storage]
            OBJ[Object Storage]
        end

        subgraph "OpenEBS (Local)"
            OPENEBS[OpenEBS Controller]
            LOCAL[Local PV]
        end

        subgraph "Consumers"
            DB[Databases]
            APPS[Applications]
            CACHE[Cache Systems]
        end
    end

    OPERATOR --> MON
    OPERATOR --> MGR
    MON --> OSD1
    MON --> OSD2
    MON --> OSD3
    OSD1 --> RBD
    OSD2 --> RBD
    OSD3 --> OBJ
    RBD --> DB
    RBD --> APPS
    OBJ --> APPS
    OPENEBS --> LOCAL
    LOCAL --> CACHE
```

### OpenEBS
**Location**: `kubernetes/infra/openebs-system/openebs/`

Container-attached storage for local persistent volumes:

**Storage Classes**:
- **Local PV**: High-performance local storage for latency-sensitive workloads
- **Dynamic Provisioning**: Automatic volume creation

**Features**:
- Snapshot support via snapshot-controller
- Volume expansion
- Integration with Kubernetes CSI

## Networking

### Network Policies
Cilium provides advanced network security through:
- **Pod-to-pod communication** control
- **Ingress/egress** traffic filtering
- **Service-to-service** security policies
- **External service** access control

### Load Balancing
- **Cilium L2 Announcements**: LoadBalancer service support
- **Istio Load Balancing**: Advanced traffic distribution
- **Service Mesh**: Intelligent routing and failover

### DNS Configuration
- **CoreDNS**: Internal cluster DNS resolution
- **External-DNS**: Automatic external DNS record management
- **Split DNS**: Separate internal and external resolution

## Security

### Network Security
```mermaid
graph TB
    subgraph "Network Security Layers"
        subgraph "Cluster Level"
            NP[Network Policies]
            CILIUM_SEC[Cilium Security]
        end

        subgraph "Service Mesh Level"
            MTLS[mTLS Encryption]
            AUTH_POLICY[Authorization Policies]
            PEER_AUTH[Peer Authentication]
        end

        subgraph "Application Level"
            RBAC[Kubernetes RBAC]
            PSP[Pod Security Policies]
        end
    end

    NP --> MTLS
    CILIUM_SEC --> AUTH_POLICY
    MTLS --> RBAC
    AUTH_POLICY --> PSP
```

### Certificate Management
- **Istio CA**: Internal certificate authority
- **Cert-Manager**: External certificate management
- **Automatic Rotation**: Certificate lifecycle management

### Access Control
- **RBAC**: Role-based access control
- **Service Accounts**: Pod identity management
- **Network Policies**: Traffic segmentation

## Maintenance and Operations

### Automated Updates
- **Renovate**: Dependency updates
- **Flux**: GitOps-driven deployments
- **Health Checks**: Automated monitoring

### Backup and Recovery
- **Volume Snapshots**: Storage backup
- **Configuration Backup**: GitOps repository
- **Disaster Recovery**: Multi-node redundancy

### Scaling Considerations
- **Horizontal Pod Autoscaling**: Automatic pod scaling
- **Vertical Pod Autoscaling**: Resource optimization
- **Cluster Autoscaling**: Node management

## Troubleshooting

### Common Issues
1. **Network Connectivity**: Check Cilium and Istio status
2. **Storage Issues**: Verify OpenEBS components
3. **Monitoring Gaps**: Validate Prometheus targets
4. **Certificate Problems**: Check cert-manager logs

### Diagnostic Commands
```bash
# Check infrastructure health
kubectl get pods -n kube-system
kubectl get pods -n istio-system
kubectl get pods -n monitoring
kubectl get pods -n openebs-system

# Verify network connectivity
cilium status
cilium connectivity test

# Check service mesh
istioctl proxy-status
istioctl analyze

# Monitor resource usage
kubectl top nodes
kubectl top pods --all-namespaces
```
