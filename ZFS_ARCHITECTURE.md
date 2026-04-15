# ZFS Storage Architecture

This fork replaces the Hetzner CSI driver and Longhorn with **ZFS-backed persistent storage** using **OpenEBS ZFS LocalPV**, providing native VolumeSnapshot support and streaming backups to S3.

## Overview

```
┌─────────────────────────────────────────────────────────────────────────┐
│                        Hetzner Cloud                                    │
│                                                                         │
│  ┌─── Control Plane ────────────────────────────────────────────────┐   │
│  │  • Talos Linux + ZFS extension (kernel module only)              │   │
│  │  • Cilium CNI, Hetzner CCM, Metrics Server                       │   │
│  │  • OpenEBS ZFS LocalPV controller                                │   │
│  │  • CSI Snapshot Controller                                       │   │
│  │  • No Cloud Volumes attached                                     │   │
│  └──────────────────────────────────────────────────────────────────┘   │
│                                                                         │
│  ┌─── Worker Node ──────────────────────────────────────────────────┐   │
│  │                                                                  │   │
│  │  System Disk (NVMe)              Hetzner Cloud Volume (50 GB)    │   │
│  │  ┌──────────────────┐            ┌──────────────────────────┐    │   │
│  │  │ EPHEMERAL part.  │            │ ZFS Pool: zfspool        │    │   │
│  │  │                  │            │                          │    │   │
│  │  │ • container imgs │            │ ┌──────────────────────┐ │    │   │
│  │  │ • emptyDir vols  │            │ │ pvc-abc (postgres)   │ │    │   │
│  │  │ • pod logs       │            │ │ pvc-def (redis)      │ │    │   │
│  │  │ • kubelet state  │            │ │ pvc-ghi (app data)   │ │    │   │
│  │  │                  │            │ └──────────────────────┘ │    │   │
│  │  │ Fast, local,     │            │                          │    │   │
│  │  │ volatile         │            │ Persistent, snapshotted, │    │   │
│  │  └──────────────────┘            │ backed up to S3          │    │   │
│  │                                  └──────────────────────────┘    │   │
│  │                                                                  │   │
│  │  DaemonSets:                                                     │   │
│  │  • zfs-init   — creates/imports ZFS pool on boot                 │   │
│  │  • zfs-backup — streams snapshots to Hetzner S3 (if enabled)     │   │
│  │  • openebs-zfs-node — CSI node plugin                            │   │
│  └──────────────────────────────────────────────────────────────────┘   │
│                                                                         │
│  ┌─── Hetzner Object Storage (S3) ──────────────────────────────────┐   │
│  │  Bucket: zfs-backups/                                            │   │
│  │    └── node-1/                                                   │   │
│  │        └── zfspool_pvc-abc/                                      │   │
│  │            ├── full-20260415-020000.zfs.gz                       │   │
│  │            ├── incr-20260416-020000.zfs.gz                       │   │
│  │            └── incr-20260417-020000.zfs.gz                       │   │
│  └──────────────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────────────┘
```

## Components

### 1. Talos Image with ZFS Extension

The Talos image includes the `siderolabs/zfs` extension, which provides:
- ZFS kernel module (loaded at boot via `kernel.modules`)
- ZFS userspace tools (`zfs`, `zpool`) on the host

The ZFS ARC (Adaptive Replacement Cache) is limited to **256 MB** by default (`zfs.zfs_arc_max = 268435456`) to leave sufficient RAM for workloads on 8 GB worker nodes.

### 2. Hetzner Cloud Volumes

Each worker node gets a dedicated Hetzner Cloud Volume (50 GB default, configurable up to 10 TB). Volumes are:
- Created by Terraform for statically provisioned workers
- Created by the ZFS init DaemonSet for autoscaler-provisioned workers
- Network-attached block devices (appear as `/dev/disk/by-id/scsi-0HC_Volume_*`)

### 3. ZFS Init DaemonSet

Runs on every worker node as an init container. On startup:

```
Is pool already online?  ──yes──► Done (idempotent)
         │ no
Can pool be imported?    ──yes──► Imported (reboot case)
         │ no
Is a volume attached?    ──yes──► zpool create -f -m legacy zfspool <device>
         │ no
         ▼
Call Hetzner API:
  • Create volume (50 GB)
  • Attach to this server
  • Wait for device
  • zpool create
```

This handles both Terraform-managed workers (volume pre-attached) and autoscaler-created workers (no volume — self-provisions via API).

### 4. OpenEBS ZFS LocalPV

Deployed via Helm as a Talos inline manifest. Provides the CSI driver that:
- Creates ZFS datasets within `zfspool` for each PVC
- Supports `ReadWriteOnce` access mode
- Supports volume expansion
- Supports CSI VolumeSnapshots

**StorageClass: `openebs-zfs`** (default)
```yaml
provisioner: zfs.csi.openebs.io
volumeBindingMode: WaitForFirstConsumer
parameters:
  poolname: zfspool
  fstype: zfs
  compression: lz4
```

**VolumeSnapshotClass: `zfspv-snapclass`** (default)
```yaml
driver: zfs.csi.openebs.io
deletionPolicy: Delete
```

### 5. CSI Snapshot Controller

The cluster-level snapshot controller (CRDs + controller deployment) from [kubernetes-csi/external-snapshotter](https://github.com/kubernetes-csi/external-snapshotter). Deployed as remote Talos manifests. Required for VolumeSnapshot API support.

### 6. ZFS Backup DaemonSet

Optional (`zfs_backup_enabled = false` by default). When enabled, deploys a DaemonSet on every worker that:

1. **Discovers targets** — queries the Kubernetes API for PVCs annotated with `zfs-backup/enabled: "true"`
2. **Resolves datasets** — maps PVC → PV name → ZFS dataset (`zfspool/<pv-name>`)
3. **Streams to S3** — pure streaming pipeline with no intermediate storage:

```
nsenter -t 1 -m -- zfs send [-i @prev] @new
  │
  │  pipe (~64 KB buffer, zero disk usage)
  ▼
gzip (or zstd)
  │
  │  pipe
  ▼
mc pipe hetzner/<bucket>/<node>/<dataset>/incr-<timestamp>.zfs.gz
```

4. **Prunes snapshots** — removes old `@backup-*` snapshots beyond the retention count

#### Container Image

The backup container (~30 MB) is Alpine-based with only:
- `bash`, `gzip`, `zstd`, `jq`, `curl` — standard tools
- `kubectl` — for PVC/PV discovery
- `mc` (MinIO Client) — for S3 uploads

**No ZFS tools in the container.** All ZFS commands run on the host via `nsenter -t 1 -m --`, which enters the host's mount namespace. This ensures exact version match between userspace tools and the kernel module.

#### PVC Annotations

| Annotation | Required | Default | Description |
|---|---|---|---|
| `zfs-backup/enabled` | **Yes** | — | Set to `"true"` to opt in |
| `zfs-backup/retention` | No | `7` | Number of snapshots to keep |
| `zfs-backup/compression` | No | `"gzip"` | `gzip` or `zstd` |

Example:
```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: postgres-data
  annotations:
    zfs-backup/enabled: "true"
    zfs-backup/retention: "14"
spec:
  storageClassName: openebs-zfs
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 20Gi
```

#### Incremental Backups

After the initial full send, all subsequent backups use `zfs send -i` (incremental), which transmits only the blocks that changed since the last snapshot. For a 20 GB volume with 500 MB of changes, only ~500 MB is uploaded instead of 20 GB.

#### Restore Procedure

```bash
# Full restore
mc cat hetzner/zfs-backups/node-1/zfspool_pvc-abc/full-20260415-020000.zfs.gz \
  | gunzip \
  | zfs receive zfspool/restored-pvc

# Apply incrementals in chronological order
mc cat hetzner/zfs-backups/node-1/zfspool_pvc-abc/incr-20260416-020000.zfs.gz \
  | gunzip \
  | zfs receive zfspool/restored-pvc
```

## Autoscaler Integration

The Hetzner cluster autoscaler creates bare servers — it has no mechanism to create or attach Cloud Volumes. The solution is a two-part approach:

1. **Talos base config** — all nodes (including autoscaler nodes) have the ZFS kernel module and extension baked in
2. **ZFS init DaemonSet** — when it starts on a new autoscaler node, it detects no volume, calls the Hetzner API to create + attach one, then creates the pool

This ensures all workers are identical regardless of how they were provisioned.

## Access Modes

| Access Mode | Supported | Notes |
|---|---|---|
| ReadWriteOnce (RWO) | ✅ | Standard — one pod mounts the volume |
| ReadWriteMany (RWX) | ❌ | Not natively supported (use NFS on ZFS if needed) |
| VolumeSnapshot | ✅ | Via CSI Snapshot Controller + OpenEBS |

For workloads requiring ReadWriteMany, deploy a simple NFS server pod backed by a ZFS PVC. This is significantly lighter than distributed storage solutions like Rook/Ceph.

## Performance Characteristics

| Metric | Value | Notes |
|---|---|---|
| Read latency | ~1-2 ms | Network-attached volume |
| Write latency | ~2-5 ms | Depends on IOPS tier |
| ZFS ARC default | 256 MB | Tune via `zfs_arc_max_bytes` |
| Compression | LZ4 | ~2:1 typical ratio, negligible CPU |
| Snapshot creation | Instant | Copy-on-write, no data copy |
| Backup overhead | ~64 KB RAM | Pure streaming, no temp files/PVCs |

## Configuration Reference

| Variable | Default | Description |
|---|---|---|
| `zfs_volume_size_gb` | `50` | Cloud Volume size per worker (GB) |
| `zfs_pool_name` | `"zfspool"` | ZFS pool name |
| `zfs_compression` | `"lz4"` | Compression algorithm |
| `zfs_arc_max_bytes` | `268435456` | ARC cache limit (bytes) |
| `openebs_helm_version` | `"4.2.0"` | OpenEBS chart version |
| `csi_snapshot_controller_version` | `"v8.0.0"` | Snapshot controller version |
| `zfs_backup_enabled` | `false` | Enable backup DaemonSet |
| `zfs_backup_schedule` | `"0 2 * * *"` | Backup cron schedule |
| `zfs_backup_retention_count` | `7` | Snapshots to retain |
| `zfs_backup_compression` | `"gzip"` | Backup stream compression |
| `zfs_backup_s3_endpoint` | `""` | S3 endpoint URL |
| `zfs_backup_s3_bucket` | `"zfs-backups"` | S3 bucket name |
| `zfs_backup_s3_access_key` | `""` | S3 access key |
| `zfs_backup_s3_secret_key` | `""` | S3 secret key |

## Files Added/Modified

| File | Action | Purpose |
|---|---|---|
| `image.tf` | Modified | Added `siderolabs/zfs`, removed Longhorn exts |
| `talos_config_base.tf` | Modified | ZFS kernel module + ARC sysctl |
| `server.tf` | Modified | Cloud Volume per worker |
| `hcloud.tf` | Modified | Removed Hetzner CSI |
| `talos_config_control_plane.tf` | Modified | Wired new manifests |
| `variables.tf` | Modified | Replaced CSI/Longhorn vars with ZFS vars |
| `longhorn.tf` | Deleted | Replaced by OpenEBS |
| `openebs_zfs.tf` | New | OpenEBS Helm + StorageClass + SnapshotClass |
| `csi_snapshot_controller.tf` | New | CSI Snapshot CRDs + controller |
| `zfs_init.tf` | New | Pool init DaemonSet config |
| `templates/zfs_init.yaml.tftpl` | New | Pool init manifest |
| `zfs_backup.tf` | New | Backup DaemonSet config |
| `templates/zfs_backup.yaml.tftpl` | New | Backup manifest + RBAC + S3 secret |
| `containers/zfs-backup/Dockerfile` | New | Backup container image |
| `containers/zfs-backup/backup.sh` | New | Backup script |
