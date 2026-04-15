# PVC Restore from S3 Backup — Implementation Plan

## Scenario

A worker node is lost (hardware failure, accidental deletion, etc.). A new worker node comes up (via Terraform re-apply or autoscaler). We need to restore one or more PVCs from their S3 backups onto the new node so workloads can resume.

## Current State — What We Have

The existing backup system streams ZFS snapshots to S3 as:
```
s3://zfs-backups/<old-node-name>/<zfspool_pvc-xxx>/
  ├── full-20260415-020000.zfs.gz       (full ZFS send)
  ├── incr-20260416-020000.zfs.gz       (incremental)
  └── incr-20260417-020000.zfs.gz       (incremental)
```

The architecture doc has a manual restore snippet:
```bash
mc cat hetzner/.../full-*.zfs.gz | gunzip | zfs receive zfspool/restored-pvc
mc cat hetzner/.../incr-*.zfs.gz | gunzip | zfs receive zfspool/restored-pvc
```

> **⚠️ This is only the ZFS layer.** Restoring the raw dataset is necessary but NOT sufficient to get a working PVC in Kubernetes. There are multiple gaps.

## Gap Analysis

### Gap 1: No Backup Metadata / Manifest

The backup stores raw ZFS streams but **no metadata** about:
- Original PVC name, namespace, size, annotations
- Original PV name (critical — OpenEBS ZFS uses PV name as dataset name)
- Chronological ordering of incremental chain
- Which incrementals belong to which full backup

Without this, the operator must manually piece together which files to restore and in what order.

### Gap 2: Node-Locality Problem

Backups are organized by `<old-node-name>`. When restoring to a **different** node, the operator needs to:
1. Know which old node hosted the PVC
2. Know the exact PV name (= ZFS dataset name under `zfspool/`)
3. Restore the dataset with the **exact original PV name** — because OpenEBS ZFS CSI expects `zfspool/<pv-name>`

### Gap 3: Kubernetes Object Re-creation

Restoring the ZFS dataset is step 1. But Kubernetes also needs:
1. **PV object** — a `PersistentVolume` that references the restored dataset, with the correct `nodeAffinity` pointing to the **new** node
2. **PV ↔ PVC binding** — the PV must be `claimRef`'d to the original PVC
3. **ZFSVolume CR** — OpenEBS tracks datasets via `ZFSVolume` custom resources. This CR must be created/updated to match the restored dataset
4. **Pod rescheduling** — once PV + PVC are bound, the StatefulSet/Deployment controller will schedule the pod on the new node

### Gap 4: Incremental Chain Integrity

If the old node died mid-cycle, the latest incremental might be incomplete. The restore procedure needs to handle:
- Identifying the last **complete** backup in the chain
- Applying incrementals in strict chronological order
- Validating after each `zfs receive`

## Proposed Solution

### Phase 1: Backup Metadata (Low effort, high value)

Enhance `backup.sh` to write a JSON manifest alongside each backup:

```json
{
  "timestamp": "20260415-020000",
  "type": "full",
  "node": "worker-1",
  "dataset": "zfspool/pvc-abc123",
  "pv_name": "pvc-abc123",
  "pvc_name": "postgres-data",
  "pvc_namespace": "default",
  "pvc_size": "20Gi",
  "pvc_storage_class": "openebs-zfs",
  "pvc_annotations": {
    "zfs-backup/enabled": "true",
    "zfs-backup/retention": "14"
  },
  "compression": "gzip",
  "snapshot_name": "zfspool/pvc-abc123@backup-20260415-020000",
  "prev_snapshot": null,
  "file": "full-20260415-020000.zfs.gz",
  "bytes_sent": 1073741824
}
```

This manifest is uploaded to S3 alongside the backup file:
```
s3://zfs-backups/<node>/zfspool_pvc-abc123/
  ├── full-20260415-020000.zfs.gz
  ├── full-20260415-020000.manifest.json    ← NEW
  ├── incr-20260416-020000.zfs.gz
  ├── incr-20260416-020000.manifest.json    ← NEW
  └── ...
```

---

### Phase 2: Restore Script (`restore.sh`)

A new script in the `zfs-backup` container that performs the full restore pipeline:

```
restore.sh --pvc <namespace/pvc-name> [--from-node <old-node>] [--point-in-time <timestamp>]
```

#### Steps:

```
1. List S3 backups
   ├── Scan all node prefixes if --from-node not given
   └── Find the PVC's backup directory via manifest.json files

2. Build restore chain
   ├── Find the latest full backup ≤ point-in-time
   └── Collect all incrementals in order between full and point-in-time

3. Validate chain integrity
   └── Each incremental's prev_snapshot must match the previous step's snapshot

4. Stream restore (on current node)
   ├── mc cat <full>.zfs.gz | gunzip | nsenter -t1 -m -- zfs receive -F zfspool/<pv-name>
   └── For each incremental:
       mc cat <incr>.zfs.gz | gunzip | nsenter -t1 -m -- zfs receive -F zfspool/<pv-name>

5. Recreate Kubernetes objects
   ├── Create PV with:
   │   ├── name: <original-pv-name>
   │   ├── nodeAffinity → current node
   │   ├── storageClassName: openebs-zfs
   │   ├── claimRef → original PVC namespace/name
   │   └── csi.volumeAttributes: openebs.io/poolname=zfspool
   ├── Create ZFSVolume CR (so OpenEBS recognizes the dataset)
   └── PVC will auto-bind if it already exists (StatefulSet recreates it)

6. Report
   └── Print summary: restored dataset, PV created, PVC status
```

> **ℹ️ Note:** The restore script needs **additional RBAC** beyond what the backup SA currently has. It needs `create` permissions on `persistentvolumes` and `zfsvolumes.zfs.openebs.io`.

---

### Phase 3: Restore Job Template

Two options for running the restore:

#### Option A: One-Shot Job (Recommended)
```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: zfs-restore-postgres
spec:
  template:
    spec:
      nodeSelector:
        kubernetes.io/hostname: "worker-2"   # target node
      containers:
        - name: restore
          image: <backup-image>
          command: ["restore.sh"]
          args: ["--pvc", "default/postgres-data", "--from-node", "worker-1"]
          # ... same env/mounts as backup DaemonSet
```

This is cleaner than a DaemonSet — you run it once, it restores, it's done.

#### Option B: Restore mode in existing DaemonSet
Add a `RESTORE_MODE` env var that, if set, triggers restore instead of backup on startup. Less clean but zero new manifests.

**Recommendation: Option A** — a Terraform template for a restore Job that you `terraform apply` with restore-specific variables.

## Files to Change

| File | Action | Purpose |
|---|---|---|
| `containers/zfs-backup/backup.sh` | MODIFY | Add manifest.json generation after each upload |
| `containers/zfs-backup/restore.sh` | NEW | Full restore pipeline script |
| `templates/zfs_backup.yaml.tftpl` | MODIFY | Expand RBAC (PV create, ZFSVolume create) |
| `templates/zfs_restore_job.yaml.tftpl` | NEW | Job template for restore operations |
| `zfs_restore.tf` | NEW | Terraform config (disabled by default) |
| `zfs_init.tf` / `zfs_init.yaml.tftpl` | NO CHANGE | Already handles empty pool creation on new nodes |

## Full Restore Procedure (After Enhancement)

```
Worker node "worker-1" dies
        │
        ▼
Terraform re-creates server (or autoscaler provisions new)
        │
        ▼
zfs-init DaemonSet creates empty zfspool on new "worker-2"
        │
        ▼
Operator runs restore Job:
  terraform apply -var="zfs_restore_enabled=true" \
                  -var="zfs_restore_pvc=default/postgres-data" \
                  -var="zfs_restore_from_node=worker-1" \
                  -var="zfs_restore_target_node=worker-2"
        │
        ▼
restore.sh:
  1. Downloads manifest chain from S3
  2. Streams full + incrementals → zfs receive
  3. Creates PV + ZFSVolume CR
  4. PVC binds → Pod schedules → Service resumes
        │
        ▼
Operator disables restore:
  terraform apply -var="zfs_restore_enabled=false"
```

## Open Questions

1. **Latest pointer**: Should we also store a `latest.json` in S3 that always points to the most recent complete backup chain? This would simplify restore — no need to scan and sort files.

2. **Pre-existing PVC**: Should the restore script handle the case where the original PVC still exists (e.g., StatefulSet recreated it as empty)? It would need to delete the empty PV/PVC first, then restore. This adds destructive operations.

3. **Terraform vs kubectl**: Should restore be purely a kubectl/shell operation (run a Job manually) or integrated into Terraform as a lifecycle resource? Terraform is more declarative but couples restore to `terraform apply`.

## Verification Plan

### Automated Tests
1. Unit test `restore.sh` with mock S3 data (mc cat from local files)
2. Test manifest generation by running backup, then validating JSON structure
3. Integration test: backup a test PVC, destroy the dataset, restore, verify data

### Manual Verification
1. Deploy a test StatefulSet with a PVC, write known data
2. Run backup cycle
3. Simulate node failure (delete worker, let Terraform recreate)
4. Run restore Job
5. Verify pod comes up with original data intact
