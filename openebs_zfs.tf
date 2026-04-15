# OpenEBS ZFS LocalPV
locals {
  openebs_namespace = {
    apiVersion = "v1"
    kind       = "Namespace"
    metadata = {
      name = "openebs"
      labels = {
        "pod-security.kubernetes.io/enforce" = "privileged"
        "pod-security.kubernetes.io/audit"   = "privileged"
        "pod-security.kubernetes.io/warn"    = "privileged"
      }
    }
  }
}

data "helm_template" "openebs_zfs" {
  name      = "openebs"
  namespace = "openebs"

  repository   = var.openebs_helm_repository
  chart        = var.openebs_helm_chart
  version      = var.openebs_helm_version
  kube_version = var.kubernetes_version

  values = [
    yamlencode({
      engines = {
        local = {
          zfs = { enabled = true }
          lvm = { enabled = false }
        }
        replicated = {
          mayastor = { enabled = false }
        }
      }
    }),
    yamlencode(var.openebs_helm_values)
  ]
}

locals {
  openebs_storage_class = {
    apiVersion = "storage.k8s.io/v1"
    kind       = "StorageClass"
    metadata = {
      name = "openebs-zfs"
      annotations = {
        "storageclass.kubernetes.io/is-default-class" = "true"
      }
    }
    provisioner          = "zfs.csi.openebs.io"
    allowVolumeExpansion = true
    volumeBindingMode    = "WaitForFirstConsumer"
    parameters = {
      poolname    = var.zfs_pool_name
      fstype      = "zfs"
      compression = var.zfs_compression
    }
  }

  openebs_snapshot_class = {
    apiVersion = "snapshot.storage.k8s.io/v1"
    kind       = "VolumeSnapshotClass"
    metadata = {
      name = "zfspv-snapclass"
      annotations = {
        "snapshot.storage.kubernetes.io/is-default-class" = "true"
      }
    }
    driver         = "zfs.csi.openebs.io"
    deletionPolicy = "Delete"
  }

  openebs_manifest = {
    name     = "openebs-zfs"
    contents = <<-EOF
      ${yamlencode(local.openebs_namespace)}
      ---
      ${data.helm_template.openebs_zfs.manifest}
      ---
      ${yamlencode(local.openebs_storage_class)}
      ---
      ${yamlencode(local.openebs_snapshot_class)}
    EOF
  }
}
