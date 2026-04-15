# CSI Snapshot Controller
# Required for VolumeSnapshot support with any CSI driver
locals {
  csi_snapshot_manifests = [
    "https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${var.csi_snapshot_controller_version}/client/config/crd/snapshot.storage.k8s.io_volumesnapshotclasses.yaml",
    "https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${var.csi_snapshot_controller_version}/client/config/crd/snapshot.storage.k8s.io_volumesnapshotcontents.yaml",
    "https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${var.csi_snapshot_controller_version}/client/config/crd/snapshot.storage.k8s.io_volumesnapshots.yaml",
    "https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${var.csi_snapshot_controller_version}/deploy/kubernetes/snapshot-controller/rbac-snapshot-controller.yaml",
    "https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${var.csi_snapshot_controller_version}/deploy/kubernetes/snapshot-controller/setup-snapshot-controller.yaml",
  ]
}
